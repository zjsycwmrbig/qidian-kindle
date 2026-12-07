.PHONY: setup test run deploy
setup:
	cd server && uv venv .venv && uv pip install -p .venv/bin/python -e ".[dev]"
test:
	cd server && .venv/bin/pytest -q
run:
	cd server && .venv/bin/python -m qidian_bridge
deploy:
	./scripts/deploy.sh
