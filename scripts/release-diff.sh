# What differs between two release dirs: sourced by scripts/hot-reload.sh (the hub) and scripts/node-hot-load.sh
# (topic nodes), so both decide restart or live load the same way.
pe_app_dir() { basename "$(ls -d "$1"/lib/polianka-*)"; }

# sys.config term with every list sorted: the compile-env list order varies between builds
# byte-equal files need no erl boot (about 1 s each); otherwise ONE boot compares both normalised terms
pe_same_config() {
  cmp -s "$1" "$2" && return 0
  erl -noshell -eval 'N=fun F(L) when is_list(L)->lists:sort([F(X)||X<-L]);F(T) when is_tuple(T)->list_to_tuple([F(X)||X<-tuple_to_list(T)]);F(M) when is_map(M)->maps:map(fun(_,V)->F(V) end,M);F(X)->X end,Rd=fun(F)->{ok,[T]}=file:consult(F),N(T) end,[A,B]=init:get_plain_arguments(),case Rd(A)=:=Rd(B) of true->halt(0);false->halt(1) end.' -extra "$1" "$2"
}

pe_deps() { ls "$1/lib" | grep -v '^polianka-' | sort; }

# why OLD cannot become NEW without a restart, one reason per line (none: a live load may do)
pe_restart_reasons() {
  local o n f
  if [ "$(pe_deps "$1")" != "$(pe_deps "$2")" ]; then echo "dependencies changed"; fi
  for f in sys.config runtime.exs vm.args env.sh; do
    o=$(ls "$1"/releases/*/"$f" 2>/dev/null | head -1) n=$(ls "$2"/releases/*/"$f" 2>/dev/null | head -1)
    if [ "$f" = sys.config ]; then pe_same_config "$o" "$n" && continue; elif cmp -s "$o" "$n"; then continue; fi
    echo "releases/$f changed"
  done
  if [ "$(ls -d "$1"/erts-* | xargs -n1 basename)" != "$(ls -d "$2"/erts-* | xargs -n1 basename)" ]; then echo "ERTS changed"; fi
  return 0
}

# the polianka modules whose .beam differs in NEW or is new there, one per line
pe_changed_mods() {
  local ob nb b m
  ob="$1/lib/$(pe_app_dir "$1")/ebin" nb="$2/lib/$(pe_app_dir "$2")/ebin"
  for b in "$nb"/*.beam; do
    m=$(basename "$b" .beam)
    cmp -s "$b" "$ob/$m.beam" || echo "$m"
  done
  return 0
}
