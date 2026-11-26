# Format config for polianka-elixir. `mix format --check-formatted` is the last gate of `mix lint` once the
# tree-wide format commit has landed (its sha goes in .git-blame-ignore-revs).
[
  import_deps: [:phoenix],
  line_length: 120,
  plugins: [],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
]
