_: {
  perSystem =
    { pkgs, ... }:
    {
      formatter = pkgs.treefmt.withConfig {
        runtimeInputs = with pkgs; [
          nixfmt
          deadnix
          oxlint
          opentofu
          prettier
          lychee
          ruff
          shellcheck
        ];
        settings = {
          on-unmatched = "info";
          formatter.no-comments = import ./_no-comments.nix { inherit pkgs; };
          formatter.nixfmt = {
            command = "nixfmt";
            includes = [ "*.nix" ];
          };
          formatter.deadnix = {
            command = "deadnix";
            options = [
              "--edit"
              "--no-lambda-arg"
              "--no-lambda-pattern-names"
            ];
            includes = [ "*.nix" ];
          };
          formatter.prettier = {
            command = "prettier";
            options = [ "--write" ];
            includes = [ "*.md" ];
          };
          formatter.lychee = {
            command = "lychee";
            type = "diagnostic";
            options = [
              "--offline"
              "--include-fragments"
            ];
            includes = [ "*.md" ];
          };
          formatter.shellcheck = {
            command = "shellcheck";
            type = "diagnostic";
            includes = [ "*.sh" ];
          };
          formatter.oxlint = {
            command = "oxlint";
            type = "diagnostic";
            options = [ "--deny-warnings" ];
            includes = [
              "*.js"
              "*.mjs"
              "*.cjs"
              "*.ts"
            ];
          };
          formatter.tofu = {
            command = "tofu";
            options = [ "fmt" ];
            includes = [
              "*.tf"
              "*.tfvars"
            ];
          };
          formatter.ruff-format = {
            command = "ruff";
            options = [
              "format"
              "--no-cache"
            ];
            includes = [ "*.py" ];
          };
          formatter.ruff-check = {
            command = "ruff";
            type = "diagnostic";
            options = [
              "check"
              "--no-cache"
              "--select"
              "E4,E7,E9,F"
            ];
            includes = [ "*.py" ];
          };
        };
      };
    };
}
