#!/usr/bin/env bash
# CI: the suite file by file, each with its own time limit, so that one hanging test cannot stall a job
# for hours and the log shows which file it was. Exit status 1 if anything failed or timed out.
# Every failed test is also reported as a GitHub error annotation (readable without the job log).
cd "$(dirname "$0")/../.." || exit 1
rc=0
annotate() { # file log: one ::error:: line per failed test, with the diagnostics that follow it
	awk -v f="$1" '
		function flush() { if (msg != "") { print "::error file=" f ",title=test failed::" msg; msg = "" } }
		/^not ok / { flush(); msg = $0; n = 0; next }
		msg != "" && /^#/ { if (n++ < 14) msg = msg "%0A" substr($0, 1, 300); next }
		{ flush() }
		END { flush() }' "$2"
}
for f in tests/*.bats; do
	echo "### $f"
	log=$(mktemp)
	timeout "${SUITE_FILE_TIMEOUT:-600}" tests/run.sh "$f" 2>&1 | tee "$log"
	r=${PIPESTATUS[0]}
	if ((r == 124)); then echo "### TIMEOUT $f"; echo "::error file=$f,title=timeout::$f timed out"; rc=1
	elif ((r != 0)); then echo "### FAILED $f"; annotate "$f" "$log"; rc=1; fi
	rm -f "$log"
done
exit $rc
