{ pkgs }:
let
  source = pkgs.writeText "bna_bills.py" (builtins.readFile ./bna_bills.py);
in
{
  inherit source;
  receiver = pkgs.writeShellApplication {
    name = "bna-bills";
    runtimeInputs = [
      pkgs.python3
      # pdftotext decrypts the RC4-128 BNA statements in a PrivateTmp dir.
      pkgs."poppler-utils"
    ];
    text = ''
      exec python3 ${source} "$@"
    '';
  };
  check =
    pkgs.runCommand "check-bna-bills"
      {
        nativeBuildInputs = [
          pkgs.python3
          pkgs."poppler-utils"
          # Encrypts a synthetic RC4-128 statement PDF for the end-to-end test.
          pkgs.qpdf
        ];
      }
      ''
        cp ${./bna_bills.py} bna_bills.py
        cp ${./test_bna_bills.py} test_bna_bills.py
        python3 test_bna_bills.py ./bna_bills.py
        cp ${./paperless_reminders.py} paperless_reminders.py
        cp ${./paperless_mail_intake.py} paperless_mail_intake.py
        cp ${./test_paperless_reminders.py} test_paperless_reminders.py
        cp ${../bna-bills.nix} bna-bills.nix
        python3 test_paperless_reminders.py ./bna_bills.py
        touch $out
      '';
}
