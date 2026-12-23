{
  description = "pwnode: PipeWire nodes whose ports (audio; video and MIDI 2.0 to come) are streams";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
    in
    {
      devShells.${system}.default = pkgs.mkShell {
        packages = [ pkgs.zig pkgs.pkg-config pkgs.pipewire pkgs.speexdsp ]; # speexdsp: pwnode-dsp
      };
    };
}
