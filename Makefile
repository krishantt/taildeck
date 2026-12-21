VERSION := $(shell cat VERSION)
.PHONY: build test package
build:
	./build.sh

test: build
	go vet ./...
	go test -race ./...
	swiftc Primary.swift PrimaryTests.swift -o build/test-primary
	build/test-primary
	./smoke.sh
	./packaging/test.sh

package: test
	./packaging/package.sh $(VERSION)
	./scripts/dmg.sh
