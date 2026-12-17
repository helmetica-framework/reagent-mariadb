chart := `awk '/^name:/{print $2}' Chart.yaml`
version := `awk '/^version:/{print $2}' Chart.yaml`
major := `awk '/^version:/{split($2, v, "."); print v[1]}' Chart.yaml`
# Prefixes the chart name in the API group, empty without the annotation
vendor := `awk '$1 == "crd.bundle.helmetica.io/vendor:" {print $2}' Chart.yaml`

REGISTRY := "oci://ghcr.io/helmetica-framework"
# Holds the released azoth dependency while `just link` points it at a checkout
AZOTH_LINK := ".azoth-link"
# Registry of a local athanor (just ignite), reachable as localhost from the host
# and as registry.kube-system.svc from inside the cluster.
ATHANOR_REGISTRY := "localhost:5000/charts"
ATHANOR_REGISTRY_INTERNAL := "registry.kube-system.svc:5000/charts"
# Namespace where chrysopoeia runs. It only watches ClaimDefinitions there.
# Empty when no cluster is reachable, so recipes that do not need one still run.
HELMETICA_NAMESPACE := `
  kubectl get deployment --all-namespaces \
      --field-selector metadata.name=chrysopoeia-controller-manager \
      -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true
`

# renovate: datasource=go depName=github.com/kyverno/chainsaw
CHAINSAW_VERSION := "v0.2.15"
CHAINSAW_CMD := "go run github.com/kyverno/chainsaw@" + CHAINSAW_VERSION

# renovate: datasource=github-releases depName=helm-unittest/helm-unittest
UNITTEST_VERSION := "v1.2.1"

# Pinned until we have a tag, renovate bumps it
# renovate: datasource=go depName=github.com/helmetica-framework/transmuter
TRANSMUTER_VERSION := "v0.0.0-20261217132117-7c21561d8c5e"
TRANSMUTER_CMD := "go run github.com/helmetica-framework/transmuter@" + TRANSMUTER_VERSION

_default:
    @just --list

# Write the values the cel: expressions compute, for the defaults and every scenario (--check to verify instead)
values *FLAGS:
    #!/usr/bin/env bash
    set -euo pipefail
    # nullglob: a reagent with no scenarios must not iterate the pattern itself
    shopt -s nullglob
    for scenario in test/unit/scenarios/*/values.yaml; do
        {{ TRANSMUTER_CMD }} values --name instance \
            -f "$scenario" \
            --output "$(dirname "$scenario")/computed.yaml" {{ FLAGS }}
    done

# Install the helm-unittest plugin, unless it is already there
_unittest:
    #!/usr/bin/env bash
    set -euo pipefail
    # No `| grep -q`: it exits on the first match, and the SIGPIPE that gives
    # helm trips pipefail often enough to make this flaky.
    installed=$(helm plugin list)
    case "$installed" in
        *unittest*) exit 0 ;;
    esac
    # helm 4 refuses an unsigned plugin source without --verify=false, and helm 3
    # has no such flag, so ask helm which one it is.
    verify=()
    help=$(helm plugin install --help 2>&1)
    case "$help" in
        *--verify*) verify=(--verify=false) ;;
    esac
    helm plugin install https://github.com/helm-unittest/helm-unittest \
        --version {{ UNITTEST_VERSION }} "${verify[@]}"

# Regenerate every snapshot, for the defaults and every scenario
gen-golden-all: values _unittest
    #!/usr/bin/env bash
    set -euo pipefail
    helm dependency update .
    helm unittest --update-snapshot --file 'test/unit/*_test.yaml' .

# Lint the chart and snapshot test the rendered templates
test: (values "--check") _unittest
    #!/usr/bin/env bash
    set -euo pipefail
    helm dependency update .
    # with the computed values: lint renders the chart, and a subchart cannot
    # iterate over a raw cel: expression
    helm lint -f test/unit/scenarios/default/computed.yaml .
    helm unittest --file 'test/unit/*_test.yaml' .

# Package the chart
build:
    helm dependency update .
    helm package .

# Develop against a local azoth checkout: just link ../azoth
link path="../azoth":
    #!/usr/bin/env bash
    set -euo pipefail
    test ! -f {{ AZOTH_LINK }} || { echo "already linked, run 'just unlink' first"; exit 1; }
    test -f "{{ path }}/Chart.yaml" || { echo "no chart at {{ path }}"; exit 1; }
    yq '.dependencies[] | select(.name == "azoth") | [.repository, .version] | .[]' \
        Chart.yaml > {{ AZOTH_LINK }}
    just _azoth-dep "file://{{ path }}" "$(yq '.version' "{{ path }}/Chart.yaml")"
    helm dependency update .

# Point the azoth dependency back at the registry
unlink:
    #!/usr/bin/env bash
    set -euo pipefail
    test -f {{ AZOTH_LINK }} || exit 0
    { read -r repository; read -r version; } < {{ AZOTH_LINK }}
    just _azoth-dep "$repository" "$version"
    rm -f {{ AZOTH_LINK }} Chart.lock charts/azoth-*.tgz
    echo "azoth dependency restored to $repository $version"

# Rewrite the azoth dependency's repository and version, leaving the rest of Chart.yaml alone
_azoth-dep repository version:
    #!/usr/bin/env bash
    set -euo pipefail
    awk -v repo='{{ repository }}' -v ver='{{ version }}' '
        /^[[:space:]]*-[[:space:]]*name:[[:space:]]*azoth[[:space:]]*$/ { inblock=1; print; next }
        /^[[:space:]]*-[[:space:]]/ { inblock=0 }
        inblock && /^[[:space:]]*repository:/ { sub(/repository:.*/, "repository: " repo); print; next }
        inblock && /^[[:space:]]*version:/ { sub(/version:.*/, "version: " ver); print; next }
        { print }
    ' Chart.yaml > Chart.yaml.tmp
    mv Chart.yaml.tmp Chart.yaml

# Refuse to run while the azoth dependency points at a local checkout
_guard-unlinked:
    #!/usr/bin/env bash
    set -euo pipefail
    repository=$(yq '.dependencies[] | select(.name == "azoth") | .repository' Chart.yaml)
    if [ -f {{ AZOTH_LINK }} ] || [ "${repository#file://}" != "$repository" ]; then
        echo "azoth is $repository, run 'just unlink' first"
        exit 1
    fi

# Push the packaged chart to the registry
push: _guard-unlinked build
    helm push {{ chart }}-{{ version }}.tgz {{ REGISTRY }}

# Read the reagent's purity: end-to-end test against a running athanor cluster (just ignite).
# The @ infront of set prevents the whole command to be echoed everytime it's invoked
[arg('pause', short="p", value="true", help='Pauses Touchstone at failing steps')]
[arg('verbose',short="v", value="true", help='Make chainsaw output verbose information')]
[arg('tests', help='Choose which tests should be run, by default the whole suite is executed')]
[doc('Run the chainsaw test suite, use "just --usage touchstone" for more information"')]
touchstone pause="false" verbose="false" *tests: _setup_upstream_crds
    #!/usr/bin/env bash
    set -euo pipefail
    test -n "{{ HELMETICA_NAMESPACE }}" \
        || { echo "chrysopoeia-controller-manager not found; is chrysopoeia installed?" >&2; exit 1; }
    set --; \
    if [ -z "{{tests}}" ]; then \
        set -- test/touchstone; \
    else \
        for arg in {{tests}}; do \
            set -- "$@" "test/touchstone/$arg"; \
        done; \
    fi; \
    {{CHAINSAW_CMD}} test --config test/touchstone/chainsaw-config.yaml "$@" \
        --set-string helmeticaNamespace={{ HELMETICA_NAMESPACE }} \
        {{ if verbose == 'true' { "" } else { "--quiet" } }} \
        {{ if pause == 'true' { "--pause-on-failure" } else { "" } }}

# Push main, tag the current commit and push the tag to trigger the release
release: _guard-unlinked
    #!/usr/bin/env bash
    set -euo pipefail
    # Abort if the Chart.yaml version on main doesn't match the working copy.
    test "$(git show main:Chart.yaml | awk '/^version:/{print $2}')" = "{{ version }}" \
        || { echo "main Chart.yaml != working {{ version }}; commit the bump first"; exit 1; }
    # Abort if this version was already released.
    if git ls-remote --exit-code --tags origin "v{{ version }}" >/dev/null 2>&1; then
        echo "tag v{{ version }} already exists; bump the Chart.yaml version first"
        exit 1
    fi
    git push origin main
    git tag v{{ version }} main
    git push origin v{{ version }}

_setup_upstream_crds:
    #!/usr/bin/env bash
    set -euo pipefail
    test -n "{{ HELMETICA_NAMESPACE }}" \
        || { echo "chrysopoeia-controller-manager not found; is chrysopoeia installed?" >&2; exit 1; }
    kubectl apply -f - <<'EOF'
    # Install and configure upstream MariaDB crds, operator and cluster
    apiVersion: image.toolkit.fluxcd.io/v1
    kind: ImageRepository
    metadata:
      name: mariadb-crds-v26
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      exclusionList:
      - ^.*\.sig$
      - ^sha256-.+$
      image: ghcr.io/mariadb-operator/charts/mariadb-operator-crds
      interval: 12h
      provider: generic
    ---
    apiVersion: source.toolkit.fluxcd.io/v1
    kind: OCIRepository
    metadata:
      name: mariadb-crds-v26
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      interval: 12h
      provider: generic
      ref:
        semver: 26.x
      timeout: 60s
      url: oci://ghcr.io/mariadb-operator/charts/mariadb-operator-crds
    ---
    apiVersion: image.toolkit.fluxcd.io/v1
    kind: ImageRepository
    metadata:
      name: mariadb-operator-v26
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      exclusionList:
      - ^.*\.sig$
      - ^sha256-.+$
      image: ghcr.io/mariadb-operator/charts/mariadb-operator
      interval: 12h
      provider: generic
    ---
    apiVersion: source.toolkit.fluxcd.io/v1
    kind: OCIRepository
    metadata:
      name: mariadb-operator-v26
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      interval: 12h
      provider: generic
      ref:
        semver: 26.x
      timeout: 60s
      url: oci://ghcr.io/mariadb-operator/charts/mariadb-operator
    ---
    apiVersion: source.toolkit.fluxcd.io/v1
    kind: OCIRepository
    metadata:
      annotations:
      name: mariadb-cluster-v26
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      interval: 12h
      provider: generic
      ref:
        semver: 26.x
      timeout: 60s
      url: oci://ghcr.io/mariadb-operator/charts/mariadb-cluster
    ---
    apiVersion: image.toolkit.fluxcd.io/v1
    kind: ImageRepository
    metadata:
      name: mariadb-cluster-v26
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      exclusionList:
      - ^.*\.sig$
      - ^sha256-.+$
      image: ghcr.io/mariadb-operator/charts/mariadb-cluster
      interval: 12h
      provider: generic
    ---
    # Install ClaimDefinitions
    apiVersion: chrysopoeia.helmetica.io/v1
    kind: ClaimDefinition
    metadata:
      annotations:
      name: v26.mariadb-crds
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      crdNames:
        kind: InfraMariaDBOperatorCRD
        plural: inframariadboperatorcrds
      provides:
      - dependencyGroup:
          name: mariadb
      reference:
        apiVersion: source.toolkit.fluxcd.io/v1
        kind: OCIRepository
        name: mariadb-crds-v26
      versionDiscovery:
        reference:
          apiVersion: image.toolkit.fluxcd.io/v1
          kind: ImageRepository
          name: mariadb-crds-v26
    ---
    apiVersion: chrysopoeia.helmetica.io/v1
    kind: ClaimDefinition
    metadata:
      annotations:
      name: v26.mariadb-operator
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      crdNames:
        kind: InfraMariaDBOperator
        plural: inframariadboperators
      manages:
      - dependencyGroup:
          name: mariadb
      reference:
        apiVersion: source.toolkit.fluxcd.io/v1
        kind: OCIRepository
        name: mariadb-operator-v26
      versionDiscovery:
        reference:
          apiVersion: image.toolkit.fluxcd.io/v1
          kind: ImageRepository
          name: mariadb-operator-v26
    ---
    apiVersion: chrysopoeia.helmetica.io/v1
    kind: ClaimDefinition
    metadata:
      annotations:
      name: v26.mariadb-cluster
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      crdNames:
        kind: MariaDBCluster
        plural: mariadbclusters
      reference:
        apiVersion: source.toolkit.fluxcd.io/v1
        kind: OCIRepository
        name: mariadb-cluster-v26
      requires:
      - dependencyGroup:
          name: mariadb
      versionDiscovery:
        reference:
          apiVersion: image.toolkit.fluxcd.io/v1
          kind: ImageRepository
          name: mariadb-cluster-v26
    ---
    # Install DependencyGroup
    apiVersion: chrysopoeia.helmetica.io/v1
    kind: DependencyGroup
    metadata:
      name: mariadb
    spec:
      clusterRules:
        - apiGroups:
            - rbac.authorization.k8s.io
          resources:
            - clusterrolebindings
          verbs:
            - create
            - list
            - patch
            - watch
            - delete
        - apiGroups:
            - authentication.k8s.io
          resources:
            - tokenreviews
          verbs:
            - create
        - apiGroups:
            - authorization.k8s.io
          resources:
            - subjectaccessreviews
          verbs:
            - create
        # MariaDB has a bug where they make an ownerReference from a cluster scoped object to a namespaced object. This is allowed in the API and just leads to a Warning event from the GC. It also means that RBAC is weird, we need cluster scoped mariadb access to namespaced resources.
        - apiGroups:
            - k8s.mariadb.com
          resources:
            - mariadbs/finalizers
          verbs:
            - update
            - patch
        # There's a race during de-provisioning, the local admin role might already be gone and then the operator gets stuck because of missing permissions
        - apiGroups:
            - k8s.mariadb.com
          resources:
            - grants
            - grants/finalizers
            - users
            - users/finalizers
            - databases
            - databases/finalizers
          verbs:
            - patch
            - update
      crds:
        - name: backups.k8s.mariadb.com
        - name: connections.k8s.mariadb.com
        - name: databases.k8s.mariadb.com
        - name: externalmariadbs.k8s.mariadb.com
        - name: grants.k8s.mariadb.com
        - name: mariadbs.k8s.mariadb.com
        - name: maxscales.k8s.mariadb.com
        - name: physicalbackups.k8s.mariadb.com
        - name: pointintimerecoveries.k8s.mariadb.com
        - name: restores.k8s.mariadb.com
        - name: sqljobs.k8s.mariadb.com
        - name: users.k8s.mariadb.com
      harnessRef:
        kind: OperatorHarness
        name: mariadb
      rules:
        - apiGroups:
            - '*'
          resources:
            - '*'
          verbs:
            - '*'
    EOF
    kubectl -n {{ HELMETICA_NAMESPACE }} wait --for condition=Ready \
        "claimdefinition/v26.mariadb-crds" --timeout 120s
    # deploy empty mariadb crd and operator for the crds to be properly installed
    kubectl apply -f - <<EOF
    apiVersion: v26.mariadb-crds.helmetica-bundles.io/bundle
    kind: InfraMariaDBOperatorCRD
    metadata:
      name: mariadb-crds
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      approval:
        strategy: Automatic
      ociUrl: oci://ghcr.io/mariadb-operator/charts/mariadb-operator-crds
      provides:
      - dependencyGroup:
          name: mariadb
      version: 26.6.0
    EOF
    kubectl -n {{ HELMETICA_NAMESPACE }} wait --for=jsonpath='{.status.releaseStatus}'=Ready \
        "inframariadboperatorcrd/mariadb-crds" --timeout 120s

    kubectl -n {{ HELMETICA_NAMESPACE }} wait --for condition=Ready \
        "claimdefinition/v26.mariadb-operator" --timeout 120s
    kubectl apply -f - <<EOF
    apiVersion: v26.mariadb-operator.helmetica-bundles.io/bundle
    kind: InfraMariaDBOperator
    metadata:
      name: mariadb-operator
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      approval:
        strategy: Automatic
      manages:
      - dependencyGroup:
          name: mariadb
      ociUrl: oci://ghcr.io/mariadb-operator/charts/mariadb-operator
      values:
        certController:
          enabled: false
        rbac:
          enabled: false
        webhook:
          enabled: false
      version: 26.6.0
    EOF
    kubectl -n {{ HELMETICA_NAMESPACE }} wait --for=jsonpath='{.status.releaseStatus}'=Ready \
        "inframariadboperator/mariadb-operator" --timeout 120s
#    #This is only needed once we use spec.galera.agent.kubernetesAuth
#    # Create clusterrolebinding to allow mariadb-operator to create clusterrolebindings
#    namespace=$(kubectl -n {{ HELMETICA_NAMESPACE }} get claim -o jsonpath="{.items[?(@.kind=='InfraMariaDBOperator')].status.instanceNamespace}")
#    kubectl apply -f - <<EOF
#    apiVersion: rbac.authorization.k8s.io/v1
#    kind: ClusterRole
#    metadata:
#      name: mariadb-operator-clusterrolebinding
#    rules:
#      - apiGroups: ["rbac.authorization.k8s.io"]
#        resources: ["clusterrolebindings"]
#        verbs: ["create", "get", "list", "watch", "update", "patch"]
#      - apiGroups: ["authentication.k8s.io"]
#        resources: ["tokenreviews"]
#        verbs: ["create", "get", "list", "watch", "update", "patch"]
#      - apiGroups: ["authorization.k8s.io"]
#        resources: ["subjectaccessreviews"]
#        verbs: ["create", "get", "list", "watch", "update", "patch"]
#    ---
#    apiVersion: rbac.authorization.k8s.io/v1
#    kind: ClusterRoleBinding
#    metadata:
#      name: mariadb-operator-clusterrolebinding
#    subjects:
#      - kind: ServiceAccount
#        name: mariadb-operator
#        namespace: $namespace
#    roleRef:
#      apiGroup: rbac.authorization.k8s.io
#      kind: ClusterRole
#      name: mariadb-operator-clusterrolebinding
#    EOF

# Install the reagent via helm install
mix namespace="default":
    {{ TRANSMUTER_CMD }} mix --namespace {{ namespace }}

# Install the reagent via helmetica into a running athanor cluster (just ignite).
# An id, when given, is folded into the API group and the source names, so a
# touchstone can run multiple tests in parallel without clashing.
infuse namespace="default" id="": _setup_upstream_crds build
    #!/usr/bin/env bash
    set -euo pipefail
    test -n "{{ HELMETICA_NAMESPACE }}" \
        || { echo "chrysopoeia-controller-manager not found; is chrysopoeia installed?" >&2; exit 1; }

    suffix=""
    if [ -n "{{ id }}" ]; then suffix="-{{ id }}"; fi
    group="v{{ major }}$suffix.{{ vendor }}{{ chart }}"

    # best effort pluralization
    lower='{{ lowercase(chart) }}'
    case "$lower" in
        *[!aeiou]y)       plural="${lower%y}ies" ;;
        *s|*x|*z|*ch|*sh) plural="${lower}es" ;;
        *)                plural="${lower}s" ;;
    esac

    ca=$(mktemp)
    trap 'rm -f "$ca"' EXIT
    kubectl -n kube-system get secret tls-server-certificate \
        -o jsonpath='{.data.ca\.crt}' | base64 -d > "$ca"
    helm push {{ chart }}-{{ version }}.tgz oci://{{ ATHANOR_REGISTRY }} --ca-file "$ca"

    # Chrysopoeia only watches ClaimDefinitions in its own namespace.
    kubectl apply -f - <<EOF
    apiVersion: source.toolkit.fluxcd.io/v1
    kind: OCIRepository
    metadata:
      name: {{ chart }}-v{{ major }}$suffix
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      interval: 5m
      provider: generic
      ref:
        semver: '>=0.0.0-0'
      url: oci://{{ ATHANOR_REGISTRY_INTERNAL }}/{{ chart }}
    ---
    apiVersion: image.toolkit.fluxcd.io/v1
    kind: ImageRepository
    metadata:
      name: {{ chart }}$suffix
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      exclusionList:
        - '^.*\.sig\$'
        - '^sha256-.+\$'
      image: {{ ATHANOR_REGISTRY_INTERNAL }}/{{ chart }}
      interval: 5m
      provider: generic
    ---
    # The name becomes the API group of the generated CRD: <name>.helmetica-bundles.io
    apiVersion: chrysopoeia.helmetica.io/v1
    kind: ClaimDefinition
    metadata:
      name: $group
      namespace: {{ HELMETICA_NAMESPACE }}
    spec:
      requires:
      - dependencyGroup:
          name: mariadb
      crdNames:
        kind: {{ capitalize(lowercase(chart)) }}
        plural: $plural
      reference:
        apiVersion: source.toolkit.fluxcd.io/v1
        kind: OCIRepository
        name: {{ chart }}-v{{ major }}$suffix
      versionDiscovery:
        reference:
          apiVersion: image.toolkit.fluxcd.io/v1
          kind: ImageRepository
          name: {{ chart }}$suffix
    EOF

    kubectl -n {{ HELMETICA_NAMESPACE }} wait --for condition=Ready \
        "claimdefinition/$group" --timeout 120s

    # Manually bump the imagerepository
    kubectl annotate imagerepository/{{ chart }}$suffix -n {{ HELMETICA_NAMESPACE }} \
        reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite

    # and the ocirepository
    kubectl annotate ocirepository/{{ chart }}-v{{ major }}$suffix -n {{ HELMETICA_NAMESPACE }} \
        reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite

    # Chrysopoeia derives kind and plural from the chart, so both are read back.
    kind=$(kubectl get crd -o jsonpath="{.items[?(@.spec.group=='$group.helmetica-bundles.io')].spec.names.kind}")
    crd=$(kubectl get crd -o jsonpath="{.items[?(@.spec.group=='$group.helmetica-bundles.io')].metadata.name}")

    kubectl create namespace {{ namespace }} --dry-run=client -o yaml | kubectl apply -f -
    kubectl apply -f - <<EOF
    apiVersion: $group.helmetica-bundles.io/bundle
    kind: $kind
    metadata:
      name: {{ chart }}
      namespace: {{ namespace }}
    spec:
      approval:
        strategy: Automatic
      version: '{{ version }}'
      # Defaults of the chart's values.yaml.
      values: {}
    EOF

    # add default intra namespace pod networking policy
    kubectl -n {{namespace}} wait --for=jsonpath='{.status.instanceNamespace}' "$crd/{{ chart }}" --timeout 60s
    instance_namespace=$(kubectl -n {{ namespace }} get "$crd/{{ chart }}" -o jsonpath='{.status.instanceNamespace}')
    kubectl apply -f - <<EOF
    apiVersion: networking.k8s.io/v1
    kind: NetworkPolicy
    metadata:
      name: set-default-allow-intra-namespace
      namespace: $instance_namespace
    spec:
      ingress:
      - from:
        - podSelector: {}
      podSelector: {}
      policyTypes:
      - Ingress
    EOF
    kubectl -n {{ namespace }} wait --for=jsonpath='{.status.releaseStatus}'=Ready \
        "$crd/{{ chart }}" --timeout 300s
    kubectl -n {{ namespace }} get "$crd/{{ chart }}" \
        -o jsonpath='{"released into namespace "}{.status.instanceNamespace}{"\n"}'

# Uninstall what mix installed
strain namespace="default":
    helm uninstall $(basename $(pwd)) -n {{ namespace }}

_remove_upstream_crds:
    #!/usr/bin/env bash
    test -n "{{ HELMETICA_NAMESPACE }}" \
        || { echo "chrysopoeia-controller-manager not found; is chrysopoeia installed?" >&2; exit 1; }
    read -r -p "Do you want to remove upstream crds? [y/N] " answer
    [[ "$answer" =~ ^[Yy]$ ]] || exit 0
    kubectl -n {{ HELMETICA_NAMESPACE }} delete \
        "inframariadboperator/mariadb-operator" \
        "inframariadboperatorcrds/mariadb-crds" \
        "claimdefinitions/v26.mariadb-cluster" \
        "claimdefinitions/v26.mariadb-operator" \
        "ocirepository/mariadb-cluster-v26" \
        "imagerepository/mariadb-cluster-v26" --ignore-not-found \
        "ocirepository/mariadb-operator-v26" \
        "imagerepository/mariadb-operator-v26" --ignore-not-found \
        "claimdefinitions/v26.mariadb-crds" \
        "ocirepository/mariadb-crds-v26" \
        "imagerepository/mariadb-crds-v26" --ignore-not-found
    kubectl delete dependencygroup/mariadb

# Uninstall what infuse installed, including the generated CRD
decant namespace="default" id="": && _remove_upstream_crds
    #!/usr/bin/env bash
    set -euo pipefail
    test -n "{{ HELMETICA_NAMESPACE }}" \
        || { echo "chrysopoeia-controller-manager not found; is chrysopoeia installed?" >&2; exit 1; }

    suffix=""
    if [ -n "{{ id }}" ]; then suffix="-{{ id }}"; fi
    group="v{{ major }}$suffix.{{ vendor }}{{ chart }}"
    crd=$(kubectl get crd -o jsonpath="{.items[?(@.spec.group=='$group.helmetica-bundles.io')].metadata.name}")

    # The instance goes first: chrysopoeia uninstalls the release behind it.
    if [ -n "$crd" ]; then
        kubectl -n {{ namespace }} delete "$crd" {{ chart }} --ignore-not-found
    fi
    kubectl -n {{ HELMETICA_NAMESPACE }} delete \
        "claimdefinition/$group" \
        "ocirepository/{{ chart }}-v{{ major }}$suffix" \
        "imagerepository/{{ chart }}$suffix" --ignore-not-found
    # Chrysopoeia owns the generated CRD, dropping its source does not remove it.
    # The CRD is cluster wide: this also takes any instance of this chart that
    # someone else claimed in another namespace.
    if [ -n "$crd" ]; then
        kubectl delete crd "$crd" --ignore-not-found
    fi
    if [ "{{ namespace }}" != default ]; then
        kubectl delete namespace {{ namespace }} --ignore-not-found
    fi

# Build the docs as they appear on docs.helmetica.io; fails on warnings
docs:
    GOPROXY=direct GOTOOLCHAIN=auto GOEXPERIMENT=jsonv2 go run github.com/helmetica-framework/rosarium@main preview .

# Build the docs and serve them on http://localhost:2020
docs-serve:
    GOPROXY=direct GOTOOLCHAIN=auto GOEXPERIMENT=jsonv2 go run github.com/helmetica-framework/rosarium@main preview . --serve :2020
