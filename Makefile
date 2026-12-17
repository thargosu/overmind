EMACS ?= emacs
PYTHON ?= python3

.PHONY: test test-python test-elisp compile

test: compile test-python test-elisp

test-python:
	$(PYTHON) -B -m unittest discover -s tests

test-elisp:
	$(EMACS) -Q --batch -L . -l tests/overmind-test.el -f ert-run-tests-batch-and-exit

# Byte-compile with warnings as errors, then drop the .elc (the package
# loads the source).
compile:
	$(EMACS) -Q --batch -L . --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile overmind.el
	rm -f overmind.elc
