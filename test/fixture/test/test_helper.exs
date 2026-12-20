# Quarantined flaky tests (test/flaky_tests.tsv, written by ci-kit's
# flaky-report): excluded from every run. The nightly job runs them with
# `--include test:<name>`, which wins over this exclusion.
flaky =
  for line <- String.split(File.read!("test/flaky_tests.tsv"), "\n"),
      not String.starts_with?(line, "#"),
      [_file, name | _] <- [String.split(line, "\t")],
      do: {:test, name}

# Tests that need the Postgres service run only with --include postgres; the
# flaky demos only when asked for by tag.
ExUnit.start(
  exclude:
    [:postgres, :flaky_demo_flaky, :flaky_demo_failing, :flaky_demo_leak, :flaky_demo_twin] ++
      flaky
)
