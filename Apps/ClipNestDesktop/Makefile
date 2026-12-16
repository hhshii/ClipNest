.PHONY: frontend test build-windows build-windows-arm64 build-darwin run clean

GOTOOLCHAIN ?= auto
export GOTOOLCHAIN

frontend:
	cd frontend && bun install --frozen-lockfile && bun run build

test: frontend
	CGO_ENABLED=0 go test -v ./...

build-windows: frontend
	mkdir -p dist
	GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -ldflags="-s -w -H=windowsgui" -o dist/ClipNest-windows-amd64.exe .

build-windows-arm64: frontend
	mkdir -p dist
	GOOS=windows GOARCH=arm64 CGO_ENABLED=0 go build -ldflags="-s -w -H=windowsgui" -o dist/ClipNest-windows-arm64.exe .

build-darwin: frontend
	mkdir -p dist
	GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 go build -ldflags="-s -w" -o dist/ClipNest-darwin-arm64 .

run: frontend
	CLIPNEST_START_VISIBLE=1 CGO_ENABLED=0 go run .

clean:
	rm -rf dist bin
