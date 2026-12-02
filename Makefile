.PHONY: all debug release clean

CONFIG ?= debug

all: debug

debug:
	swift build -c debug

release:
	swift build -c release

clean:
	rm -rf .build
