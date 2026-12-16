package main

import (
	"log"
	"os"
	"path/filepath"
	"runtime"
	"sync"

	"github.com/egoist/mygo"
	"github.com/hhshii/clip-nest/Apps/ClipNestDesktop/assets"
	"github.com/hhshii/clip-nest/Apps/ClipNestDesktop/internal/clipboard"
	"github.com/hhshii/clip-nest/Apps/ClipNestDesktop/internal/config"
	"github.com/hhshii/clip-nest/Apps/ClipNestDesktop/internal/service"
)

// StateChangedEvent pushes live AppStateDTO snapshots to the embedded WebView.
var StateChangedEvent = mygo.NewEvent[service.AppStateDTO]("clipnest:state")

type desktopApp struct {
	mu       sync.Mutex
	svc      *service.ClipNestService
	win      *mygo.Window
	tray     *mygo.Tray
	trayMenu *mygo.Menu
	quitting bool
}

func (a *desktopApp) toggleWindow() {
	a.mu.Lock()
	win := a.win
	a.mu.Unlock()
	if win == nil {
		return
	}
	if win.IsVisible() && !win.IsMinimized() {
		win.Hide()
	} else {
		win.Show()
		win.Restore()
		win.Focus()
	}
}

func (a *desktopApp) showWindow() {
	a.mu.Lock()
	win := a.win
	a.mu.Unlock()
	if win == nil {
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
	if menu == nil {
		return
	}
	if item := menu.ItemByID("toggle-monitor"); item != nil {
		if paused {
			item.SetLabel("恢复剪贴板监听")
		} else {
			item.SetLabel("暂停剪贴板监听")
		}
	}
}

func (a *desktopApp) setupUI() {
	initialHidden := mygo.App.WasOpenedAtLogin()
	if os.Getenv("CLIPNEST_START_VISIBLE") == "1" {
		initialHidden = false
	}

	win := mygo.NewWindow(mygo.WindowOptions{
		Title:           "剪存 ClipNest",
		URL:             "/",
		Width:           400,
		Height:          560,
		MinWidth:        360,
		MinHeight:       480,
		MaxWidth:        520,
		MaxHeight:       760,
		Hidden:          true,
		BackgroundColor: "light-dark(#f6f7f9, #16181d)",
		StateKey:        "clipnest-main",
		SkipTaskbar:     runtime.GOOS == "windows",
	})
	win.SetIcon(assets.BuildTrayIconPNG(false))

	win.OnReadyToShow(func() {
		if !initialHidden {
			win.Show()
			win.Focus()
		}
	})

	win.OnClose(func(e *mygo.CloseEvent) {
		a.mu.Lock()
		quitting := a.quitting
		a.mu.Unlock()
		if !quitting {
			e.PreventDefault()
			win.Hide()
		}
	})

	pauseLabel := "暂停剪贴板监听"
	if a.svc.GetState().Settings.MonitoringPaused {
		pauseLabel = "恢复剪贴板监听"
	}

	trayMenu := mygo.NewMenu([]*mygo.MenuItem{
		{
			ID:    "toggle-window",
			Label: "显示 / 隐藏剪存",
			Click: func(*mygo.MenuItem, *mygo.Window) { a.toggleWindow() },
		},
		{
			ID:    "toggle-monitor",
			Label: pauseLabel,
			Click: func(*mygo.MenuItem, *mygo.Window) {
				paused := a.svc.GetState().Settings.MonitoringPaused
				a.svc.SetMonitoringPaused(!paused)
			},
		},
		mygo.Separator(),
		{
			Label: "退出剪存",
			Role:  mygo.RoleQuit,
		},
	})

	tray, err := mygo.NewTray(mygo.TrayOptions{
		ID:             "app.fawen.clipnest.tray",
		Icon:           assets.TrayIconPNG(),
		IconIsTemplate: runtime.GOOS == "darwin",
		ToolTip:        "剪存 ClipNest",
	})
	if err != nil {
		log.Printf("clipnest: tray unavailable: %v", err)
	} else {
		if runtime.GOOS == "linux" {
			tray.SetMenu(trayMenu)
		} else {
			tray.OnClick(func() { a.toggleWindow() })
			tray.OnRightClick(func() {
				tray.SetMenu(trayMenu)
				defer tray.SetMenu(nil)
				tray.PopUpMenu()
			})
		}
	}

	a.mu.Lock()
	a.win = win
	a.tray = tray
	a.trayMenu = trayMenu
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

	dataDir := resolveDataDir()
	cfgStore, err := config.NewStore(dataDir)
	if err != nil {
		log.Fatalf("clipnest: init config store: %v", err)
	}

	app := &desktopApp{}
	mon := clipboard.NewMonitor()

	svc, err := service.New(cfgStore, mon, service.PlatformHooks{
		SetOpenAtLogin: func(enabled bool) error {
			return mygo.App.SetOpenAtLogin(enabled)
		},
		OpenAtLogin: func() bool {
			return mygo.App.OpenAtLogin()
		},
		RevealInFolder: func(path string) error {
			mygo.Shell.ShowItemInFolder(path)
			return nil
		},
		OpenExternal: func(u string) error {
			return mygo.Shell.OpenExternal(u)
		},
		BroadcastState: func(state service.AppStateDTO) {
			StateChangedEvent.Broadcast(state)
		},
		Quit: func() {
			mygo.App.Quit()
		},
		SyncTrayMenu: app.syncTrayPauseLabel,
	}, service.Options{})
	if err != nil {
		log.Fatalf("clipnest: init service: %v", err)
	}
	app.svc = svc

	mygo.BindAs("ClipNest", svc)

	mygo.App.OnSecondInstance(func(_ []string, _ string) {
		app.showWindow()
	})
	mygo.App.OnActivate(func(hasVisibleWindows bool) {
		if !hasVisibleWindows {
			app.showWindow()
		}
	})
	mygo.App.OnWindowAllClosed(func() {
		// Stay alive in the system tray until explicitly quit.
	})
	mygo.App.OnBeforeQuit(func(*mygo.QuitEvent) {
		app.mu.Lock()
		app.quitting = true
		app.mu.Unlock()
	})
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
