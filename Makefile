# Handbook tasks. Works with GNU make on Linux, macOS, WSL and Windows (Git Bash or cmd).
# Windows without make: use tools/tasks.ps1 (same target names).

ifeq ($(OS),Windows_NT)
  PY := .venv/Scripts/python.exe
  SYS_PY := py -3
else
  PY := .venv/bin/python
  SYS_PY := python3
endif

LABS := labs

.PHONY: help venv serve build linkcheck flashcards check \
        lab-request-up lab-request-down \
        lab-supply-chain-static lab-supply-chain-up lab-supply-chain-down

help:
	@echo "Site:   make venv | serve | build | linkcheck | check"
	@echo "Cards:  make flashcards        (validate flashcards/*.csv)"
	@echo "Labs:   make lab-request-up | lab-request-down"
	@echo "        make lab-supply-chain-static   (no Docker needed)"
	@echo "        make lab-supply-chain-up | lab-supply-chain-down"
	@echo "See LABS.md for what has actually been run, and on which versions."

venv:
	$(SYS_PY) -m venv .venv
	$(PY) -m pip install --upgrade pip
	$(PY) -m pip install -r requirements.txt

serve:
	$(PY) -m mkdocs serve

# Strict: any warning (broken link, missing nav file, bad anchor) fails the build.
build:
	$(PY) -m mkdocs build --strict

# Checks relative links and anchors in every Markdown file, including files outside docs/.
linkcheck:
	$(PY) tools/check_links.py

flashcards:
	$(PY) tools/check_flashcards.py

check: build linkcheck flashcards

# --- Labs (bash scripts; need Docker + kind unless stated) ---

lab-request-up:
	bash $(LABS)/02-life-of-a-request/setup.sh

lab-request-down:
	bash $(LABS)/02-life-of-a-request/teardown.sh

lab-supply-chain-static:
	bash $(LABS)/06-supply-chain/run-static.sh

lab-supply-chain-up:
	bash $(LABS)/06-supply-chain/cluster/setup.sh

lab-supply-chain-down:
	bash $(LABS)/06-supply-chain/cluster/teardown.sh
