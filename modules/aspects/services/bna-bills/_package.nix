{ pkgs }:
{
  check =
    pkgs.runCommand "check-bna-bills"
      {
        nativeBuildInputs = [
          pkgs.python3
        ];
      }
      ''
        python3 -B -m unittest discover -s ${./.} -v
        touch "$out"
      '';
}
