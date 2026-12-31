{ den, ... }:
{
  den.aspects.iota = {
    includes = [
      den.aspects.locations._.oci-micro
      den.aspects.disko-oci-micro
    ];
  };
}
