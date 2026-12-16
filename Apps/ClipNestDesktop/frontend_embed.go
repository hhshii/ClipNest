package main

import (
	"embed"
	"io/fs"
)

//go:embed all:frontend/dist
var embeddedFrontend embed.FS

func frontendFS() fs.FS {
	sub, err := fs.Sub(embeddedFrontend, "frontend/dist")
	if err != nil {
		panic("clipnest: missing embedded frontend/dist: " + err.Error())
	}
	return sub
}
