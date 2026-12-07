# flakegate (Ruby)

A port of Go's flakegate (~/github/flakegate, github.com/golibco/flakegate). Keep it in step:
read PORTING.md before changing behavior, and follow it to sync Go changes.

- Check: `bundle exec rake` runs `srb tc` then the tests. Both must pass.
- `lib/` is `# typed: strict` with `sig`s on every method; use `T::Struct`/`T::Enum` for data.
- `lib/flakegate/driver/*.rb` run inside the user's bundle: standard library and the test
  framework only, no sorbet-runtime, so `# typed: true` without `sig`s.
- Mirror the Go names (snake_case) and doc comments, so Go diffs map onto this code.
- After `bundle update`, regenerate RBIs with `bundle exec tapioca gems`.
