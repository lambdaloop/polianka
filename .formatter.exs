# Format config for polianka-elixir. `mix format --check-formatted` is the first gate of `mix lint`; the tree-wide
# format commit is listed in .git-blame-ignore-revs.
[
  import_deps: [:phoenix],
  line_length: 120,
  plugins: [],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
]
