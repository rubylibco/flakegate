# flakegate (Ruby)

Started as a port of Go's flakegate (github.com/golibco/flakegate) and now evolves on its own;
it is not kept in step with Go. Read PORTING.md (origins, file map, design decisions) before
changing behavior, and update it when a decision there changes.

- Check: `bundle exec rake` runs `srb tc` then the tests. Both must pass.
- `lib/` is `# typed: strict` with `sig`s on every method; use `T::Struct`/`T::Enum` for data.
- `lib/flakegate/driver/*.rb` run inside the user's bundle: standard library and the test
  framework only, no sorbet-runtime, so `# typed: true` without `sig`s.
- Prefer clear Ruby names; Go-style names left from the port may be renamed when that reads better.
- After `bundle update`, regenerate RBIs with `bundle exec tapioca gems`.
