{
  ...
}:
let
  gitAliases = {
    g = "git";

    gst = "git status";
    gss = "git status -s";
    gsb = "git status -sb";

    ga = "git add";
    gaa = "git add --all";
    gau = "git add --update";
    gapa = "git add --patch";
    gap = "git apply";

    gb = "git branch -vv";
    gba = "git branch -a -v";
    gbd = "git branch -d";
    gbD = "git branch -D";
    gbl = "git blame -b -w";

    gc = "git commit -v";
    "gc!" = "git commit -v --amend";
    gca = "git commit -v -a";
    gcm = "git commit -m";
    gcam = "git commit -a -m";
    gcfx = "git commit --fixup";

    gcf = "git config --list";
    gcl = "git clone";

    gco = "git checkout";
    gcb = "git checkout -b";
    gsw = "git switch";
    gswc = "git switch --create";

    gd = "git diff";
    gdca = "git diff --cached";
    gds = "git diff --stat";
    gdsc = "git diff --stat --cached";
    gdt = "git diff-tree --no-commit-id --name-only -r";
    gdto = "git difftool";

    gf = "git fetch";
    gfa = "git fetch --all --prune";
    gfo = "git fetch origin";

    gl = "git pull";
    gll = "git pull origin";
    glr = "git pull --rebase";
    gup = "git pull --rebase";

    gp = "git push";
    "gp!" = "git push --force-with-lease";
    gpo = "git push origin";
    "gpo!" = "git push --force-with-lease origin";
    gpv = "git push --no-verify";

    glg = "git log --stat";
    glgg = "git log --graph";
    glgga = "git log --graph --decorate --all";
    glo = "git log --oneline --decorate --color";
    glog = "git log --oneline --decorate --color --graph";
    gloga = "git log --oneline --decorate --color --graph --all";

    gm = "git merge";
    gma = "git merge --abort";
    gmt = "git mergetool --no-prompt";

    grb = "git rebase";
    grba = "git rebase --abort";
    grbc = "git rebase --continue";
    grbi = "git rebase --interactive";
    grbs = "git rebase --skip";

    grh = "git reset";
    grhh = "git reset --hard";
    grhpa = "git reset --patch";

    grs = "git restore";
    grss = "git restore --source";
    grst = "git restore --staged";

    grm = "git rm";
    grmc = "git rm --cached";

    grev = "git revert";

    ggrep = "git grep";
    grl = "git rev-list";

    gr = "git remote -vv";
    grv = "git remote -v";
    gra = "git remote add";
    grmv = "git remote rename";
    grrm = "git remote remove";
    grpo = "git remote prune origin";
    grset = "git remote set-url";

    gsh = "git show";

    gsta = "git stash";
    gstp = "git stash pop";
    gstd = "git stash drop";
    gstl = "git stash list";
    gsts = "git stash show --text";
  };
in
{
  den.aspects.shell = {
    # The devenv wrapper puts Cachix on PATH.
    provides.to-hosts.nixos.nix.settings = {
      extra-substituters = [
        "https://cachix.cachix.org"
        "https://devenv.cachix.org"
      ];
      extra-trusted-public-keys = [
        "cachix.cachix.org-1:eWNHQldwUO7G2VkjpnjDbWwy4KQ/HNxht7H4SSoMckM="
        "devenv.cachix.org-1:w1cLUi8dv3hnoSPGAuibQv+f9TZLr6cv/Hm9XgU50cw="
      ];
    };

    homeManager =
      {
        osConfig,
        pkgs,
        lib,
        ...
      }:
      {
        programs.btop.enable = true;

        programs.devenv.enable = true;

        programs.direnv = {
          enable = true;
          nix-direnv.enable = true;
          silent = true;
        };

        programs.bash = {
          enable = true;
          initExtra = ''
            if [ -z "$TMUX" ] && [ -n "$SSH_TTY" ]; then
              tmux new-session -A -s ssh
            fi

            set -o vi
          '';
        };

        home.shellAliases = {
          su = "sudo -s";
          v = "nvim";
          meminfo = "free -hlt";
          cpuinfo = "lscpu";
          md = "mkdir -pv";
          btctl = "bluetoothctl";

          sys = "systemctl";
          sysu = "systemctl --user";
          syslist = "systemctl list-unit-files";

          cl = "sudo nixos-container list";
          crs = "sudo nixos-container restart";
          csh = "sudo nixos-container root-login";
          crun = "sudo nixos-container run";
          clo = "journalctl -xeu 'container@*'";
          cps = "systemctl list-units 'container@*'";
          cst = "sudo systemctl start container@";
          csp = "sudo systemctl stop container@";

          vo = "cd ~/Documents/obsidian/ && $EDITOR .";

          vn = "cd ${osConfig.programs.nh.flake}; $EDITOR flake.nix";

          nrs = "nh os switch";
          nrb = "nh os boot";
          nrt = "nh os test";

          nrsu = "sudo systemctl start --no-block nixos-upgrade.service; journalctl -fu nixos-upgrade.service";
          nrbu = "nrb";

          ln = "ln -i";
          mv = "mv -i";

          rg = "rga";
          rt = "trash put";

          chown = "chown --preserve-root";
          chmod = "chmod --preserve-root";
          chgrp = "chgrp --preserve-root";
          top = "btop";
        }
        // gitAliases
        // (with pkgs; {
          diff = "${lib.getExe colordiff}";
          cat = "${lib.getExe bat}";
          df = "${lib.getExe duf} -hide-mp /home/containers/\\* -only local";
          du = "${lib.getExe dust} -x";

          rpi = "${lib.getExe' mosh "mosh"} pi";
          pc = "${lib.getExe' mosh "mosh"} alpha";
          eps = "${lib.getExe' mosh "mosh"} epsilon";

          ns = "${lib.getExe nix-search-tv} print | fzf --preview '${lib.getExe nix-search-tv} preview {}' --scheme history";
        });
      };
  };
}
