.PHONY: check verify

check:
	python3 -IB scripts/check.py check

verify:
	python3 -IB scripts/check.py verify
