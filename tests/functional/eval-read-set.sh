#!/usr/bin/env bash

source common.sh

flake="$TEST_ROOT/eval-read-set-flake"
mkdir -p "$flake"

cat > "$flake/flake.nix" <<'EOF'
{
  outputs = { self }: {
    selected = import ./used.nix;
    ignored = import ./unused.nix;
    stamped = builtins.toString self.lastModified;
    stampedThroughSourceInfo = self.sourceInfo.narHash;
    identified = builtins.hashString "sha256" (builtins.unsafeDiscardStringContext self.outPath);
    presence = self ? lastModified;
    sourceDerivation = derivation {
      name = "read-set-source";
      system = "x86_64-linux";
      builder = "builtin:read-set";
      src = self;
    };
    filteredSourceDerivation = derivation {
      name = "filtered-read-set-source-derivation";
      system = "x86_64-linux";
      builder = "builtin:read-set";
      src = builtins.path {
        path = ./.;
        name = "filtered-read-set-source";
        filter = path: type:
          type == "directory" || builtins.baseNameOf path == "used.nix";
      };
    };
  };
}
EOF
printf '42\n' > "$flake/used.nix"
printf 'abort "must stay lazy"\n' > "$flake/unused.nix"

first="$TEST_ROOT/read-set-first.json"
second="$TEST_ROOT/read-set-second.json"
filtered="$TEST_ROOT/read-set-filtered.json"
recursive="$TEST_ROOT/read-set-recursive.json"
derived="$TEST_ROOT/read-set-derived.json"

[[ $(nix eval --json "$flake#selected" --write-read-set "$first") == 42 ]]
jq -e '
  .schema_id == "nix-eval-read-set"
  and .recursive_path_dependencies
  and (.installable | endswith("#selected"))
  and (.locked_flake | contains("narHash="))
  and any(.entries[]; .access == "file" and .outcome == "present" and .source_path == "/flake.nix" and .fingerprint != null)
  and any(.entries[]; .access == "file" and .outcome == "present" and .source_path == "/used.nix" and .fingerprint != null)
  and all(.entries[]; .source_path != "/unused.nix")
' "$first" >/dev/null

[[ $(nix eval --json "$flake#selected" --write-read-set "$second") == 42 ]]
cmp "$first" "$second"

nix eval --raw "$flake#sourceDerivation.drvPath" --write-read-set "$recursive" >/dev/null
jq -e '
  any(.entries[];
    .access == "recursive-path"
    and .outcome == "present"
    and .source_path == "/"
    and .fingerprint != null)
' "$recursive" >/dev/null

nix eval --raw "$flake#filteredSourceDerivation.drvPath" --write-read-set "$derived" >/dev/null
if ! jq -e --arg store "$NIX_STORE_DIR/" '
  any(.entries[];
    .access == "derived-path"
    and .outcome == "present"
    and .source_path == "/"
    and (.logical_path | startswith($store))
    and (.logical_path | endswith("-filtered-read-set-source"))
    and .fingerprint != null)
' "$derived" >/dev/null; then
  jq . "$derived"
  false
fi

fingerprint=$(jq -r 'first(.entries[] | select(.source_path == "/used.nix") | .fingerprint)' "$first")
[[ $(nix eval --json "$flake#selected" --write-read-set "$filtered" \
  --read-set-fingerprint "$fingerprint") == 42 ]]
jq -e --arg fingerprint "$fingerprint" '
  .requested_fingerprints == [$fingerprint]
  and any(.entries[]; .source_path == "/used.nix" and .fingerprint == $fingerprint)
  and all(.entries[]; .fingerprint == null or .fingerprint == $fingerprint)
' "$filtered" >/dev/null

ambient="$TEST_ROOT/ambient-source"
printf 'ambient\n' > "$ambient"
ambientReadSet="$TEST_ROOT/read-set-ambient.json"
[[ $(nix eval --impure --raw --expr "builtins.readFile $ambient" --write-read-set "$ambientReadSet") == ambient ]]
jq -e 'any(.entries[]; .access == "file" and .fingerprint == null)' "$ambientReadSet" >/dev/null

expectStderr 1 nix eval --json "$flake#selected" --write-read-set "$first" \
  | grepQuiet "already exists"
expectStderr 1 nix eval --json "$flake#selected" \
  --read-set-fingerprint "$fingerprint" | grepQuiet "requires --write-read-set"

identity="$TEST_ROOT/read-set-identity.json"
nix eval --raw "$flake#stamped" --write-read-set "$identity" >/dev/null
jq -e --arg fingerprint "$fingerprint" '
  .root_identity_dependencies
  and any(.entries[]; .access == "root-identity" and .source_path == "/lastModified" and .fingerprint == $fingerprint)
' "$identity" >/dev/null

throughSourceInfo="$TEST_ROOT/read-set-identity-source-info.json"
nix eval --raw "$flake#stampedThroughSourceInfo" --write-read-set "$throughSourceInfo" >/dev/null
jq -e 'any(.entries[]; .access == "root-identity" and .source_path == "/narHash" and .fingerprint != null)' \
  "$throughSourceInfo" >/dev/null

identified="$TEST_ROOT/read-set-identity-out-path.json"
nix eval --raw "$flake#identified" --write-read-set "$identified" >/dev/null
jq -e 'any(.entries[]; .access == "root-identity" and .source_path == "/outPath" and .fingerprint != null)' \
  "$identified" >/dev/null

for unused in selected presence; do
  withoutIdentity="$TEST_ROOT/read-set-no-identity-$unused.json"
  nix eval --json "$flake#$unused" --write-read-set "$withoutIdentity" >/dev/null
  jq -e '.root_identity_dependencies and all(.entries[]; .access != "root-identity")' "$withoutIdentity" >/dev/null
done

recursiveIdentity="$TEST_ROOT/read-set-identity-recursive.json"
nix eval --raw "$flake#sourceDerivation.drvPath" --write-read-set "$recursiveIdentity" >/dev/null
jq -e '
  any(.entries[]; .access == "recursive-path" and .source_path == "/")
  and any(.entries[]; .access == "root-identity" and .source_path == "/outPath")
' "$recursiveIdentity" >/dev/null
