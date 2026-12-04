# Local Path Provisioner for kubeadm clusters
# K3s bundles this, kubeadm does not.
# Provides a default StorageClass using hostPath volumes.
{
  k8s,
  config,
  lib,
  pkgs,
  ...
}:

let
  markerFile = "/var/lib/local-path-provisioner-setup-done";

  # Pinned version + SHA256 verified at build time by Nix
  lppVersion = "v0.0.38";
  lppManifest = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/rancher/local-path-provisioner/${lppVersion}/deploy/local-path-storage.yaml";
    sha256 = "85003e103b1582ec3e745ed89b3f6d9f92b669c8cab5324b9016014200d23fe8";
  };

  longhornCfg = config.cluster.storage.longhorn;
  isDefaultClass = !(longhornCfg.enable && longhornCfg.defaultStorageClass);
  configHash = builtins.hashString "sha256" "${lppVersion}-${lib.boolToString isDefaultClass}";
in
lib.mkIf (config.cluster.isBootstrap && config.cluster.kubernetes.engine == "kubeadm") ({
  systemd.services.local-path-provisioner-setup = {
    description = "Setup Local Path Provisioner";
    after = [
      "kube-apiserver.service"
      "kubelet.service"
    ];
    wants = [
      "kube-apiserver.service"
      "kubelet.service"
    ];
    # TIER 1: Infrastructure (needed before storage tier)
    wantedBy = [ "k8s-infrastructure.target" ];
    before = [ "k8s-infrastructure.target" ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      ExecStart = pkgs.writeShellScript "local-path-provisioner-setup" ''
        ${k8s.libShSource}

        setup_preamble_hash "${markerFile}" "Local Path Provisioner" "${configHash}"
        wait_for_api

        echo "Installing Local Path Provisioner (${lppVersion})..."

        $KUBECTL apply -f ${lppManifest}

        # Uses hostPath volumes; baseline PSS blocks them.
        ensure_namespace local-path-storage privileged

        echo "Waiting for Local Path Provisioner to be ready..."
        wait_for_pod local-path-storage "app=local-path-provisioner"

        ${lib.optionalString isDefaultClass ''
          echo "Setting local-path as default StorageClass..."
          $KUBECTL patch storageclass local-path -p '{"metadata": {"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
        ''}

        print_success "Local Path Provisioner" \
          "StorageClass: local-path${lib.optionalString isDefaultClass " (default)"}" \
          "Storage path: /opt/local-path-provisioner"

        create_marker "${markerFile}" "${configHash}"
      '';
    };
  };
})
