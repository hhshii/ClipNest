package main

import (
	"log"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"sync/atomic"

	"github.com/egoist/mygo"
	"github.com/hhshii/ClipNest/Apps/ClipNestDesktop/assets"
	"github.com/hhshii/ClipNest/Apps/ClipNestDesktop/internal/clipboard"
	"github.com/hhshii/ClipNest/Apps/ClipNestDesktop/internal/config"
	"github.com/hhshii/ClipNest/Apps/ClipNestDesktop/internal/service"
)

var StateChangedEvent = mygo.NewEvent[service.AppStateDTO]("clipnest:state")

type desktopApp struct {
	mu       sync.Mutex
	svc      *service.ClipNestService
	win      *mygo.Window
	tray     *mygo.Tray
	trayMenu *mygo.Menu
	quitting atomic.Bool
}

func pauseMenuLabel(paused bool) string {
	if paused {
		return "恢复剪贴板监听"
	}
	return "暂停剪贴板监听"
}

func (a *desktopApp) setWindowVisible(toggle bool) {
	a.mu.Lock()
	win := a.win
	a.mu.Unlock()
	if win == nil {
		return
	}
	if toggle && win.IsVisible() && !win.IsMinimized() {
		win.Hide()
		return
	}
	win.Show()
	win.Restore()
	win.Focus()
}

func (a *desktopApp) syncTrayPauseLabel(paused bool) {
	a.mu.Lock()
	menu := a.trayMenu
	a.mu.Unlock()
	if menu != nil {
		if item := menu.ItemByID("toggle-monitor"); item != nil {
			item.SetLabel(pauseMenuLabel(paused))
		}
	}
}

func (a *desktopApp) setupUI() {
	initialHidden := mygo.App.WasOpenedAtLogin() && os.Getenv("CLIPNEST_START_VISIBLE") != "1"
	win := mygo.NewWindow(mygo.WindowOptions{
		Title: "剪存 ClipNest", URL: "/", Width: 400, Height: 560,
		MinWidth: 360, MinHeight: 480, MaxWidth: 520, MaxHeight: 760,
		Hidden: true, BackgroundColor: "light-dark(#f6f7f9, #16181d)",
		StateKey: "clipnest-main", SkipTaskbar: runtime.GOOS == "windows",
	})
	win.SetIcon(assets.BuildTrayIconPNG(false))
	win.OnReadyToShow(func() {
		if !initialHidden {
			win.Show()
			win.Focus()
		}
	})
	win.OnClose(func(e *mygo.CloseEvent) {
		if !a.quitting.Load() {
			e.PreventDefault()
			win.Hide()
		}
	})

	trayMenu := mygo.NewMenu([]*mygo.MenuItem{
		{ID: "toggle-window", Label: "显示 / 隐藏剪存", Click: func(*mygo.MenuItem, *mygo.Window) { a.setWindowVisible(true) }},
		{ID: "toggle-monitor", Label: pauseMenuLabel(a.svc.GetState().Settings.MonitoringPaused), Click: func(*mygo.MenuItem, *mygo.Window) {
			a.svc.SetMonitoringPaused(!a.svc.GetState().Settings.MonitoringPaused)
		}},
		mygo.Separator(),
		{Label: "退出剪存", Role: mygo.RoleQuit},
	})
	tray, err := mygo.NewTray(mygo.TrayOptions{
		ID: "app.fawen.clipnest.tray", Icon: assets.TrayIconPNG(),
		IconIsTemplate: runtime.GOOS == "darwin", ToolTip: "剪存 ClipNest",
	})
	if err != nil {
		log.Printf("clipnest: tray unavailable: %v", err)
	} else if runtime.GOOS == "linux" {
		tray.SetMenu(trayMenu)
	} else {
		tray.OnClick(func() { a.setWindowVisible(true) })
		tray.OnRightClick(func() { tray.SetMenu(trayMenu); defer tray.SetMenu(nil); tray.PopUpMenu() })
	}

	a.mu.Lock()
	a.win, a.tray, a.trayMenu = win, tray, trayMenu
	a.mu.Unlock()
	if err := a.svc.Start(); err != nil {
		log.Printf("clipnest: service start error: %v", err)
	}
}

func resolveDataDir() string {
	if custom := os.Getenv("CLIPNEST_DATA_DIR"); custom != "" {
		return custom
	}
	if dir, err := mygo.App.Path(mygo.PathUserData); err == nil && dir != "" {
		return dir
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".clipnest")
}

func main() {
	mygo.App.SetName("ClipNest")
	mygo.App.SetVersion("0.1.0")
	if !mygo.App.RequestSingleInstanceLock() {
		return
	}
	if runtime.GOOS == "darwin" {
		mygo.App.SetActivationPolicy(mygo.ActivationPolicyAccessory)
	}
	mygo.SetFrontend(frontendFS())

	cfgStore, err := config.NewStore(resolveDataDir())
	if err != nil {
		log.Fatalf("clipnest: init config store: %v", err)
	}
	app := &desktopApp{}
	svc, err := service.New(cfgStore, clipboard.NewMonitor(), service.PlatformHooks{
		SetOpenAtLogin: mygo.App.SetOpenAtLogin, OpenAtLogin: mygo.App.OpenAtLogin,
		RevealInFolder: func(p string) error { mygo.Shell.ShowItemInFolder(p); return nil },
		OpenExternal:   mygo.Shell.OpenExternal,
		BroadcastState: func(st service.AppStateDTO) { StateChangedEvent.Broadcast(st) },
		Quit:           mygo.App.Quit, SyncTrayMenu: app.syncTrayPauseLabel,
	}, service.Options{})
	if err != nil {
		log.Fatalf("clipnest: init service: %v", err)
	}
	app.svc = svc
	mygo.BindAs("ClipNest", svc)

	mygo.App.OnSecondInstance(func([]string, string) { app.setWindowVisible(false) })
	mygo.App.OnActivate(func(hasVisible bool) {
		if !hasVisible {
			app.setWindowVisible(false)
		}
	})
	mygo.App.OnWindowAllClosed(func() {})
	mygo.App.OnBeforeQuit(func(*mygo.QuitEvent) { a := app; a.quitting.Store(true) })
	mygo.App.OnWillQuit(func(*mygo.QuitEvent) {
		app.svc.Shutdown()
		app.mu.Lock()
		tray := app.tray
		app.tray = nil
		app.mu.Unlock()
		if tray != nil {
			tray.Destroy()
		}
	})
	mygo.App.WhenReady(app.setupUI)
	if err := mygo.App.Run(); err != nil {
		log.Fatal(err)
	}
}
