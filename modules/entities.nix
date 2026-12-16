{ ... }:
{
  den.hosts = {
    x86_64-linux = {
      alpha = {
        moshPort = 60000;
        serviceAddress = "100.80.210.20";
        lanAddress = "192.168.0.18";
        users.repparw = { };
      };

      iota = {
        serviceAddress = "100.81.73.3";
        users.repparw.classes = [ ];
      };

      mu = {
        serviceAddress = "100.92.101.78";
        users.repparw.classes = [ ];
      };
    };

    aarch64-linux = {
      epsilon = {
        moshPort = 60002;
        serviceAddress = "100.98.41.63";
        users.repparw = { };
      };

      pi = {
        moshPort = 60001;
        serviceAddress = "100.75.79.3";
        lanAddress = "192.168.0.4";
        users.repparw = { };
      };
    };
  };
}
