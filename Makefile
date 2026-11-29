# SPDX-FileCopyrightText: 2026 VisorCraft LLC
# SPDX-License-Identifier: GPL-3.0-only
#
# CaiShen image build helpers.
#
# Builds use the docker image format so the Dockerfile HEALTHCHECK is preserved;
# podman's default OCI format silently drops it. `docker build` always honors
# HEALTHCHECK and needs no flag.

IMAGE ?= caishen
TAG   ?= latest
# Optional CaiShen git ref override, e.g. `make build TAG=edge REF=master`.
REF   ?=

BUILD_ARGS := --format docker
ifneq ($(REF),)
BUILD_ARGS += --build-arg CAISHEN_REF=$(REF)
endif

.PHONY: build build-docker
build:
	podman build $(BUILD_ARGS) -t $(IMAGE):$(TAG) .

build-docker:
	docker build $(if $(REF),--build-arg CAISHEN_REF=$(REF)) -t $(IMAGE):$(TAG) .
