.PHONY: check check-strict fmt test
check:
	@bash scripts/check.sh
check-strict:
	@STRICT=1 bash scripts/check.sh
test: check
fmt:
	@bash scripts/check.sh --fmt
