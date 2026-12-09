# Docker Registry + UI
#
# Authentication model:
#   - Anonymous GET/HEAD (pulls)
#   - BasicAuth required for push/delete (POST/PUT/PATCH/DELETE)
#   - UI requires auth
# htpasswd credentials live in agenix secret tls-htpasswd.age.
#
# config.nix:
#   services.docker-registry = true;
#
# secrets/registry-htpasswd.age:
#   Raw htpasswd file content. Generate with:
#     htpasswd -Bc htpasswd ci-user
#     agenix -e secrets/registry-htpasswd.age < htpasswd
#
# URLs:
#   Registry: https://registry.<subdomain>.<domain>
#   UI:       https://registry-ui.<subdomain>.<domain>
#
# Push example:
#   docker login registry.<subdomain>.<domain>
#   docker push registry.<subdomain>.<domain>/myimage:latest
{
  k8s,
  config,
  lib,
  ...
}:

let

  # htpasswd secret for Traefik BasicAuth (key must be 'users').
  # Must exist before manifests.yaml applies the Middleware that references it,
  # otherwise push requests 503 during the first bootstrap window.
  prepare = ''
    ${k8s.libShSource}
    set -euo pipefail
    wait_for_api
    ensure_namespace container-registry

    echo "Creating registry htpasswd secret..."
    HTPASSWD_CONTENT=$(cat "${config.age.secrets.registry-htpasswd.path}")
    $KUBECTL create secret generic registry-htpasswd \
      --namespace container-registry \
      --from-literal=users="$HTPASSWD_CONTENT" \
      --dry-run=client -o yaml | $KUBECTL apply -f -
  '';

  registry = {
    inherit prepare;
    namespace = "container-registry";
    repo = {
      name = "docker-registry";
      url = "https://twuni.github.io/docker-registry.helm";
    };
    chart = "docker-registry/docker-registry";
    version = "3.0.0";
    tier = "core";
    valuesFile = ./values-registry.yaml;
    manifests = [ ./manifests.yaml ];
    # TLS handled by the default TLSStore in traefik-system (see tls-secret.nix).
  };

  uiChartVersion = "1.1.4";
  uiName = "docker-registry-ui-docker-registry-ui-user-interface";

  ui = {
    namespace = "container-registry";
    repo = {
      name = "docker-registry-ui";
      url = "https://helm.joxit.dev";
    };
    chart = "docker-registry-ui/docker-registry-ui";
    version = uiChartVersion;
    tier = "core";
    valuesFile = ./values-ui.yaml;
    preInstall = ''
      APP_VERSION=$($HELM show chart docker-registry-ui/docker-registry-ui --version ${uiChartVersion} \
        | sed -n 's/^appVersion: *//p' | tr -d '"')
      LIVE_VERSION=$($KUBECTL -n container-registry get deployment ${uiName} --ignore-not-found \
        -o jsonpath='{.spec.selector.matchLabels.app\.kubernetes\.io/version}')
      if [ -n "$APP_VERSION" ] && [ -n "$LIVE_VERSION" ] && [ "$LIVE_VERSION" != "$APP_VERSION" ]; then
        echo "Deleting ${uiName}: its selector pins version $LIVE_VERSION, the chart has $APP_VERSION"
        $KUBECTL -n container-registry delete deployment ${uiName}
      fi
    '';
    ingresses = [
      {
        host = "registry-ui";
        service = uiName;
        port = 80;
      }
    ];
    middlewares = [
      {
        name = "registry-auth";
        namespace = "container-registry";
      }
    ];
  };
in
lib.mkIf (config.cluster.isBootstrap && config.cluster.services.docker-registry) {
  age.secrets.registry-htpasswd = {
    file = "${config.cluster.secretsPath}/registry-htpasswd.age";
  };

  k8s.helmReleases.docker-registry = registry;
  k8s.helmReleases.docker-registry-ui = ui;
}
