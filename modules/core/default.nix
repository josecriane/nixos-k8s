{
  config,
  lib,
  pkgs,
  ...
}:

{
  imports = [
    ../options.nix
    ./nix.nix
    ./users.nix
    ./ssh.nix
    ./security.nix
    ./encryption.nix
    ./smart.nix
    ./network.nix
  ];

  # Timezone and locale
  time.timeZone = config.cluster.timezone;
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = {
    LC_TIME = "en_US.UTF-8";
  };

  # Base system packages
  environment.systemPackages = with pkgs; [
    vim
    git
    curl
    wget
    htop
    btop
    tmux
    jq
    yq-go
    tree
    ncdu
    duf
    ripgrep
    fd
    smartmontools
  ];

  # Firmware updates
  services.fwupd.enable = config.cluster.firmwareUpdates.enable;

  # Disable graphical interface
  services.xserver.enable = false;

  systemd.services.systemd-vconsole-setup.serviceConfig.TimeoutStartSec = "30s";

  # Swap - disabled when using kubeadm (kubelet doesn't support swap by default)
  swapDevices = lib.mkIf (config.cluster.kubernetes.engine != "kubeadm") [
    {
      device = "/swapfile";
      size = 16384;
    }
  ];

  # Enable documentation
  documentation.enable = true;
  documentation.man.enable = true;
}
