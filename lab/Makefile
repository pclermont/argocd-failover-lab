# Argo CD failover lab — rebuildable entry points.
# make up     : full lab (networks, infra, clusters, argocd, bootstrap, terraform)
# make down   : full teardown
SHELL := /bin/bash
# LAB = the directory this Makefile lives in (clone-portable; was pinned to $(HOME))
LAB   := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
STATE := $(LAB)/state

.PHONY: up down infra clusters coredns argocd bootstrap tf tf-apply hosts gitleaks preflight

# clusters before infra: kind provides the `kind` docker network the
# infra containers attach to.
up: preflight hosts clusters infra coredns argocd bootstrap tf

infra: hosts
	bash $(LAB)/scripts/00-prepare.sh

hosts:
	bash $(LAB)/scripts/00-hosts-check.sh

clusters:
	bash $(LAB)/scripts/10-clusters.sh

coredns:
	bash $(LAB)/scripts/20-coredns.sh

argocd:
	bash $(LAB)/scripts/30-install-argocd.sh

bootstrap:
	bash $(LAB)/scripts/40-bootstrap.sh

tf:
	bash $(LAB)/scripts/50-terraform.sh

preflight:
	bash $(LAB)/scripts/00-preflight.sh

tf-apply:
	bash $(LAB)/scripts/50-terraform.sh apply

down:
	bash $(LAB)/scripts/90-down.sh

gitleaks:
	bash $(LAB)/scripts/99-gitleaks.sh
