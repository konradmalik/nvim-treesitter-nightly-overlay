{ inputs, ... }:
final: prev:
with prev;
let
  inherit (neovimUtils) grammarToPlugin;

  overrides = prev: {
  };

  # nixpkgs' buildGrammar runs a bare `tree-sitter generate`, which evaluates
  # grammar.js with node and fails for grammars that `require` npm packages.
  # Mirror nvim-treesitter's install.lua `do_generate` instead: generate from
  # src/grammar.json (unless generate_from_json = false), with the ABI of the
  # libtree-sitter neovim links (vim.treesitter.language_version) and the
  # native JS runtime.
  buildGrammar =
    {
      generate ? false,
      generateFromJson ? true,
      ...
    }@args:
    tree-sitter.buildGrammar (
      removeAttrs args [ "generateFromJson" ]
      // lib.optionalAttrs generate {
        env = (args.env or { }) // {
          TREE_SITTER_JS_RUNTIME = "native";
        };
        preBuild = ''
          abi=$(sed -n 's/^#define TREE_SITTER_LANGUAGE_VERSION //p' ${lib.getDev tree-sitter}/include/tree_sitter/api.h)
          tree-sitter generate --abi "$abi" ${lib.optionalString generateFromJson "src/grammar.json"}
        '';
      }
    );

  generatedGrammars =
    let
      generated = callPackage ./generated.nix {
        inherit buildGrammar;
      };
    in
    lib.overrideExisting generated (overrides generated);

  generatedDerivations = lib.filterAttrs (_: lib.isDerivation) generatedGrammars;

  # add aliases so grammars from `tree-sitter` are overwritten in `withPlugins`
  # for example, for ocaml_interface, the following aliases will be added
  #   ocaml-interface
  #   tree-sitter-ocaml-interface
  #   tree-sitter-ocaml_interface
  builtGrammars =
    generatedGrammars
    // lib.concatMapAttrs (
      k: v:
      let
        replaced = lib.replaceStrings [ "_" ] [ "-" ] k;
      in
      {
        "tree-sitter-${k}" = v;
      }
      // lib.optionalAttrs (k != replaced) {
        ${replaced} = v;
        "tree-sitter-${replaced}" = v;
      }
    ) generatedDerivations;

  allGrammars = lib.attrValues generatedDerivations;

  # Usage:
  # pkgs.vimPlugins.nvim-treesitter.withPlugins (p: [ p.c p.java ... ])
  # or for all grammars:
  # pkgs.vimPlugins.nvim-treesitter.withAllGrammars
  withPlugins =
    f:
    let
      grammars = (f (tree-sitter.builtGrammars // builtGrammars));

      # nvim-treesitter does not know grammars that only nixpkgs has, those bring their own queries
      byOrigin = lib.partition (g: g ? passthru.name) grammars;

      # Grammars that are required by a provided grammar, directly or not
      toKeys = map (name: {
        key = name;
      });
      required = map (r: r.key) (
        builtins.genericClosure {
          startSet = toKeys (lib.concatMap (g: g.requires or [ ]) grammars);
          operator = r: toKeys (builtGrammars.${r.key}.requires or [ ]);
        }
      );

      # Append grammars from required that exist in builtGrammars (they actually have a parser)
      # Need to split these out as some "requires" elements from parsers.lua are just queries
      # from nvim-treesitter/runtime/queries
      finalGrammars =
        grammars
        ++ map (name: builtGrammars.${name}) (
          builtins.filter (name: builtins.hasAttr name builtGrammars) required
        );

      runtimeQueries = lib.concatStringsSep " " ((map (g: g.passthru.name) byOrigin.right) ++ required);

      ownQueries = lib.concatMapStringsSep " " (g: "${grammarToPlugin g}/queries/*") byOrigin.wrong;

      bundle = final.symlinkJoin {
        name = "nvim-treesitter-bundle";
        paths = map grammarToPlugin finalGrammars;
      };
    in
    final.vimPlugins.nvim-treesitter.overrideAttrs (old: {
      postInstall =
        old.postInstall
        +
        # bash
        ''
          # ensure runtime queries get linked to RTP (:TSInstall does this too)
          mkdir -p $out/queries
          for grammar in ${runtimeQueries}; do
              ln -sfT $src/runtime/queries/$grammar $out/queries/$grammar
          done

          for queries in ${ownQueries}; do
              # the glob stays as is when a grammar has no queries
              if [ -d "$queries" ]; then ln -sfT "$queries" "$out/queries/$(basename "$queries")"; fi
          done

          # patch nvim-treesitter with parser bundle path
          ln -sfT ${bundle}/parser $out/parser
          substituteInPlace $out/lua/nvim-treesitter/config.lua \
            --replace-fail "install_dir = vim.fs.joinpath(vim.fn.stdpath('data') --[[@as string]], 'site')," \
            "install_dir = '$out'"
        '';
    });

  withAllGrammars = withPlugins (_: allGrammars);
in
{
  vimPlugins = prev.vimPlugins.extend (
    final': prev': {
      nvim-treesitter = (
        prev'.nvim-treesitter.overrideAttrs (old: rec {
          src = inputs.nvim-treesitter;
          name = "${old.pname}-${src.rev}";
          # TSInstall/TSInstallFromGrammar/TSUpdate/TSUninstall mutate the parser
          # install dir, which is read-only under Nix, so remove them (TSLog is
          # harmless and kept). Fail the build if upstream stops defining any of
          # them, so this patch can't silently rot.
          postPatch = ''
            for cmd in TSInstall TSInstallFromGrammar TSUpdate TSUninstall; do
              grep -q "nvim_create_user_command('$cmd'" plugin/nvim-treesitter.lua \
                || { echo "overlay.nix: upstream no longer defines $cmd, review the removal patch"; exit 1; }
              printf '\nvim.api.nvim_del_user_command("%s")\n' "$cmd" >> plugin/nvim-treesitter.lua
            done
          '';
          passthru = (prev'.nvim-treesitter.passthru or { }) // {
            inherit
              builtGrammars
              allGrammars
              grammarToPlugin
              withPlugins
              withAllGrammars
              ;

            grammarPlugins = lib.mapAttrs (_: grammarToPlugin) generatedDerivations;
          };

          nvimSkipModules = [ "nvim-treesitter._meta.parsers" ];
        })
      );
    }
  );

}
