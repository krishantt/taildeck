VERSION := $(shell cat VERSION)
.PHONY: build test package
build:
	./build.sh

test: build
	python3 scripts/test-notices.py
	go vet ./...
	go test -race ./...
	swiftc Primary.swift DNSTrust.swift TailscaleClient.swift RoutePlan.swift ProfileLifecycle.swift DeviceCheck.swift PrimaryTests.swift -o build/test-primary
	build/test-primary
	./scripts/test-deck.sh
	./smoke.sh
	./packaging/test.sh

package: test
	./packaging/package.sh $(VERSION)
	./scripts/dmg.sh
