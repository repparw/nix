{ ... }:
{
  den.hosts = {
    x86_64-linux = {
      alpha = {
        serviceAddress = "100.80.210.20";
        lanAddress = "192.168.0.18";
        users.repparw = { };
      };

      iota = {
        serviceAddress = "100.81.73.3";
        prebuildPackages = false;
        users.repparw.classes = [ ];
      };

      mu = {
        serviceAddress = "100.92.101.78";
        prebuildPackages = false;
        users.repparw.classes = [ ];
      };
    };

    aarch64-linux = {
      epsilon = {
        serviceAddress = "100.98.41.63";
        users.repparw = { };
      };

      pi = {
        serviceAddress = "100.75.79.3";
        lanAddress = "192.168.0.4";
        users.repparw = { };
      };
    };
  };
}
