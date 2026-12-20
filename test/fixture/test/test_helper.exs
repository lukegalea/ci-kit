# Tests that need the Postgres service run only with --include postgres.
ExUnit.start(exclude: [:postgres])
