module github.com/hhshii/clip-nest/Apps/ClipNestDesktop

go 1.27.3

require (
	github.com/egoist/mygo v0.10.0
	github.com/hhshii/clip-nest/Packages/ClipNestCoreGo v0.0.0
	golang.org/x/sys v0.48.0
)

require (
	github.com/ebitengine/purego v0.11.1 // indirect
	github.com/gorilla/websocket v1.5.3 // indirect
	golang.org/x/net v0.59.0 // indirect
	golang.org/x/text v0.43.0 // indirect
)

replace github.com/hhshii/clip-nest/Packages/ClipNestCoreGo => ../../Packages/ClipNestCoreGo
