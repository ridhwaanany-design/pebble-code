APP := build/Build/Products/Release/Pebble Code.app

.PHONY: project app run install clean

project:
	xcodegen generate

app: project
	xcodebuild -project PebbleCode.xcodeproj -scheme PebbleCode -configuration Release -derivedDataPath build build | grep -E "error:|BUILD"

run: app
	open "$(APP)"

install: app
	rm -rf "/Applications/Pebble Code.app"
	cp -R "$(APP)" /Applications/

clean:
	rm -rf build PebbleCode.xcodeproj
