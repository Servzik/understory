# Handbook tasks. Works with GNU make on Linux, macOS, WSL and Windows (Git Bash or cmd).
# Windows without make: the PowerShell commands are in docs/00-start-here/setup.md.

ifeq ($(OS),Windows_NT)
  PY := .venv/Scripts/python.exe
  SYS_PY := py -3
else
  PY := .venv/bin/python
  SYS_PY := python3
endif

LABS := labs

.PHONY: help venv venv-labs doctor serve build linkcheck flashcards check \
        lab-request-up lab-request-down \
        lab-supply-chain-static lab-supply-chain-up lab-supply-chain-down

help:
	@echo "Site:   make venv | serve | build | linkcheck | check"
	@echo "Cards:  make flashcards        (validate flashcards/*.csv)"
	@echo "Labs:   make doctor            (is this computer ready for the labs?)"
	@echo "        make venv-labs         (adds Checkov, for the policy-as-code labs)"
	@echo "        make lab-request-up | lab-request-down"
	@echo "        make lab-supply-chain-static   (no Docker needed)"
	@echo "        make lab-supply-chain-up | lab-supply-chain-down"
	@echo "Setup guide: docs/00-start-here/setup.md. What was run, and on what: LABS.md."

venv:
	$(SYS_PY) -m venv .venv
	$(PY) -m pip install --upgrade pip
	$(PY) -m pip install -r requirements.txt

venv-labs: venv
	$(PY) -m pip install -r requirements-labs.txt

doctor:
	bash tools/doctor.sh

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
