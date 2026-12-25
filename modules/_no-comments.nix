{ pkgs }:
let
  inherit (pkgs) lib;
  extensions = {
    bash = "*.{sh,bash}";
    css = "*.css";
    hcl = "*.{tf,tfvars,hcl}";
    javascript = "*.{js,mjs,cjs}";
    lua = "*.lua";
    nix = "*.nix";
    python = "*.py";
    typescript = "*.ts";
    yaml = "*.{yaml,yml}";
  };
  shebang = {
    regex = "^#![ \\t]*/";
    range = {
      start = {
        line = 0;
        column = 0;
      };
      end.line = 0;
    };
  };
  exceptions = {
    bash.any = [
      shebang
      { regex = "^# shellcheck [a-z-]+="; }
    ];
    python = shebang;
    nix = shebang;
    yaml = {
      regex = "^#\\s*v?\\d+(\\.\\d+)*(-[\\w.]+)?\\s*$";
      follows = {
        kind = "block_mapping_pair";
        regex = "^uses:\\s+\\S+@[a-fA-F0-9]{40}$";
      };
    };
  };
  rule =
    language:
    builtins.toJSON {
      inherit language;
      id = "no-comments-${language}";
      severity = "error";
      message = "Remove the comment. Explain the decision in the commit or PR.";
      rule = {
        kind = "comment";
      }
      // lib.optionalAttrs (exceptions ? ${language}) {
        not = exceptions.${language};
      };
    };
  rules = pkgs.writeText "no-comments.yml" (
    lib.concatMapStringsSep "\n---\n" rule (lib.attrNames extensions)
  );
in
{
  command = lib.getExe pkgs.ast-grep;
  type = "diagnostic";
  options = [
    "scan"
    "--rule"
    rules
    "--report-style"
    "short"
  ];
  includes = lib.attrValues extensions;
  excludes = [
    "flake.nix"
    "*.sops.yaml"
    "**/.terraform.lock.hcl"
  ];
}
