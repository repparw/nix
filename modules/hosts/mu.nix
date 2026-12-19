{ den, ... }:
{
  den.aspects.mu = {
    includes = [
      den.aspects.locations._.oci-micro
    ];
  };
}
