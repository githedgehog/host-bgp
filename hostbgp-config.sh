#!/bin/bash

# Usage:
# ./hostbgp-config.sh [ASN] <VPC-SUBNET-NAME-1>:v=<VLAN>:i=<INTERFACE1>[,<ALIAS1>][:i=<INTERFACE2>[,<ALIAS2>]...]:a=<ADDRESS1>[:a=<ADDRESS2>...] [<VPC-SUBNET-NAME-2>:...] [--mtu <MTU>] [--routes <PREFIX1>:i=<INTERFACE>[:d=<DISTANCE>] [<PREFIX2>:...]] [--roce <INTERFACE-OR-ALIAS1>:a=<ADDRESS1> [<INTERFACE-OR-ALIAS2>:a=<ADDRESS2>...]]

OUTPUT_FILE="/etc/frr/frr.conf"
DEFAULT_ASN=64999
# Jumbo frames by default: 9000 bytes of payload plus room for the RoCE/UDP
# encapsulation overhead, matching what the fabric is provisioned with.
DEFAULT_MTU=9036

# Validate ASN
function valid_asn() {
  [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 4294967295 ]
}

# Validate VLAN (0-4095)
function valid_vlan() {
  [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 0 ] && [ "$1" -le 4095 ]
}

# Validate interface
function valid_interface() {
  local iface="$1"
  # Must be non-empty
  [[ -n "$iface" ]] || return 1
  # Allow only alphanumeric characters, underscore, and dash
  [[ "$iface" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  # Enforce typical Linux interface name length limit (15 characters)
  [[ "${#iface}" -le 15 ]]
}

# Check that an existing interface is in fact a VLAN sub-interface of the
# given parent with the given VLAN ID, so an alias (or the default
# <parent>.<vlan> name) is never silently reused for an unrelated link.
function iface_is_vlan_of() {
  local name="$1" parent="$2" vlan="$3"
  local info
  info="$(ip -d link show dev "$name" 2>/dev/null)" || return 1
  [[ "$info" =~ ^[0-9]+:\ ${name}@${parent}: ]] || return 1
  [[ "$info" =~ vlan\ (protocol\ [^\ ]+\ )?id\ ${vlan}([^0-9]|$) ]] || return 1
}

# Validate interface for static routes: same as valid_interface, but also
# allows a .<VLAN> suffix since routes may target a VLAN sub-interface
# (e.g. eth0.100) created by this script for a VPC arg
function valid_route_interface() {
  local iface="$1"
  [[ -n "$iface" ]] || return 1
  [[ "$iface" =~ ^[a-zA-Z0-9_-]+(\.[0-9]+)?$ ]] || return 1
  [[ "${#iface}" -le 15 ]]
}

# Validate IPv4 prefix (any mask 0-32)
function valid_ipv4_prefix() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
  IP="${1%%/*}"
  IFS=. read -r a b c d <<< "$IP"
  for octet in $a $b $c $d; do
    [ "$octet" -ge 0 ] && [ "$octet" -le 255 ] || return 1
  done
  return 0
}

# Validate IPv4 /32
function valid_ipv4_32() {
  [[ "$1" == */32 ]] && valid_ipv4_prefix "$1"
}

# Validate administrative distance (1-255)
function valid_distance() {
  [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 255 ]
}

# Validate VPC names (alphanumeric, hyphens, underscores)
function valid_vpc_name() {
    [[ "$1" =~ ^[a-zA-Z0-9_-]+$ ]]
}

# Validate MTU: 68 is the smallest MTU an IPv4 link may have (RFC 791), 65535
# the largest value the kernel accepts on a netdev. Drivers impose their own
# tighter limits, which is why setting it is best-effort at runtime.
function valid_mtu() {
  [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 68 ] && [ "$1" -le 65535 ]
}

declare -A MTU_SET
function set_mtu() {
  local iface="$1"
  [[ -n "${MTU_SET[$iface]}" ]] && return 0
  MTU_SET[$iface]=1
  ip l set dev "${iface}" mtu "${MTU}" || echo "warning: could not set MTU ${MTU} on interface ${iface}" >&2
}

ASN="$DEFAULT_ASN"
if valid_asn "$1"; then
  ASN="$1"
  shift
fi

MTU="$DEFAULT_MTU"
VPC_ARGS=()
ROUTE_ARGS=()
ROCE_ARGS=()
SECTION="vpc"
EXPECT_MTU=0
for ARG in "$@"; do
  # --mtu takes a value and does not open a section, so it may appear anywhere
  if [ "$EXPECT_MTU" -eq 1 ]; then
    MTU="$ARG"
    EXPECT_MTU=0
    continue
  fi
  case "$ARG" in
    --mtu)
      EXPECT_MTU=1
      continue
      ;;
    --mtu=*)
      MTU="${ARG#--mtu=}"
      continue
      ;;
    --routes)
      SECTION="routes"
      continue
      ;;
    --roce)
      SECTION="roce"
      continue
      ;;
  esac
  case "$SECTION" in
    vpc)
      VPC_ARGS+=("$ARG")
      ;;
    routes)
      ROUTE_ARGS+=("$ARG")
      ;;
    roce)
      ROCE_ARGS+=("$ARG")
      ;;
  esac
done

if [ "$EXPECT_MTU" -eq 1 ]; then
  echo "--mtu requires a value" >&2
  exit 1
fi
if ! valid_mtu "$MTU"; then
  echo "Invalid MTU: $MTU (hint: must be an integer between 68 and 65535)" >&2
  exit 1
fi

if [ "${#VPC_ARGS[@]}" -lt 1 ]; then
  echo "Usage: $0 [ASN] <VPC-SUBNET-NAME-1>:v=<VLAN>:i=<INTERFACE1>[,<ALIAS1>][:i=<INTERFACE2>[,<ALIAS2>]...]:a=<ADDRESS1>[:a=<ADDRESS2>...] [<VPC-SUBNET-NAME-2>:...] [--mtu <MTU>] [--routes <PREFIX1>:i=<INTERFACE>[:d=<DISTANCE>] [<PREFIX2>:...]] [--roce <INTERFACE-OR-ALIAS1>:a=<ADDRESS1> [<INTERFACE-OR-ALIAS2>:a=<ADDRESS2>...]]"
  echo "ASN will default to 64999 if not provided"
  echo "Addresses should be IPv4 /32"
  echo "VLAN 0 means untagged"
  echo "At least one VPC subnet is required, and at least one interface, VLAN and address per VPC; parameters (v=, i=, a=) can appear in any order"
  echo "Every VPC interface handled by this script (parent, plus the VLAN sub-interface when VLAN is non-zero) is set to MTU ${DEFAULT_MTU} unless --mtu <MTU> (68-65535) overrides it; failing to apply the MTU is only a warning"
  echo "Each i= may include an optional ,<ALIAS> (e.g. i=eth0,vpc0) used to name the generated VLAN sub-interface instead of the default <INTERFACE>.<VLAN>, which can exceed the OS interface name length limit; the alias is only valid when VLAN is non-zero"
  echo "Static routes are optional and specified after --routes as <PREFIX>:i=<INTERFACE>[:d=<DISTANCE>]; PREFIX is an IPv4 CIDR, DISTANCE (1-255) defaults to FRR's default if omitted"
  echo "RoCE addresses are optional and specified after --roce as <INTERFACE-OR-ALIAS>:a=<ADDRESS>; each address (IPv4 /32) is assigned to that interface and advertised only on that interface's BGP session; the interface must also be a VPC interface (i=), referenced by either its name or its alias if one was set, one address per interface"
  exit 1
fi

VIP_CONFIG=""
NETWORK_CONFIG=""
NEIGHBOR_CONFIG=""
ROUTE_MAP_CONFIG=""
STATIC_ROUTE_CONFIG=""
ROCE_CONFIG=""
ROCE_IFACE_CONFIG=""
ROCE_NETWORK_CONFIG=""
declare -A VPC_NAMES_SEEN
declare -A ROCE_ADDR
declare -A ROCE_MATCHED
declare -A ALIAS_SEEN

# Parse --roce args into a map (base interface or alias -> IPv4 /32 address). Each RoCE
# address rides the existing VPC session on its interface, so binding to the
# effective neighbor (and any VLAN sub-interface) happens later in the VPC loop.
for ARG in "${ROCE_ARGS[@]}"; do
  if [[ "$ARG" != *:* ]]; then
    echo "Invalid --roce argument: $ARG (hint: use <INTERFACE-OR-ALIAS>:a=<ADDRESS/32>)" >&2
    exit 1
  fi
  IFACE="${ARG%%:*}"
  REST="${ARG#*:}"

  ADDR=""
  IFS=':' read -ra PARTS <<< "$REST"
  for PART in "${PARTS[@]}"; do
    case "$PART" in
      a=*)
        ADDR="${PART#a=}"
        ;;
      *)
        echo "Unknown parameter: $PART" >&2
        exit 1
        ;;
    esac
  done

  if ! valid_interface "$IFACE"; then
    echo "Invalid RoCE interface: $IFACE in argument: $ARG" >&2
    exit 1
  fi
  if [[ -z "$ADDR" ]] || ! valid_ipv4_32 "$ADDR"; then
    echo "Invalid or missing RoCE address in argument: $ARG (hint: must be IPv4 /32)" >&2
    exit 1
  fi
  if [[ -n "${ROCE_ADDR[$IFACE]}" ]]; then
    echo "Duplicate RoCE interface detected: $IFACE (one address per interface)" >&2
    exit 1
  fi
  ROCE_ADDR[$IFACE]="$ADDR"
done

for ARG in "${VPC_ARGS[@]}"; do
  # Split on first colon to get VPC-SUBNET-NAME and the rest
  VPC_SUBNET_NAME="${ARG%%:*}"
  REST="${ARG#*:}"

  VLAN=""
  INTERFACES=()
  ALIASES=()
  ADDRESSES=()

  # Parse the rest, split by colon
  IFS=':' read -ra PARTS <<< "$REST"
  for PART in "${PARTS[@]}"; do
    case "$PART" in
      v=*)
        VLAN="${PART#v=}"
        ;;
      i=*)
        IFACE_SPEC="${PART#i=}"
        INTERFACES+=("${IFACE_SPEC%%,*}")
        if [[ "$IFACE_SPEC" == *,* ]]; then
          ALIASES+=("${IFACE_SPEC#*,}")
        else
          ALIASES+=("")
        fi
        ;;
      a=*)
        ADDRESSES+=("${PART#a=}")
        ;;
      *)
        echo "Unknown parameter: $PART" >&2
        exit 1
        ;;
    esac
  done

  # Validation
  if [[ -z "$VPC_SUBNET_NAME" ]]; then
    echo "Missing VPC subnet name in argument: $ARG" >&2
    exit 1
  fi
  if ! valid_vpc_name "$VPC_SUBNET_NAME"; then
    echo "Invalid VPC subnet name: $VPC_SUBNET_NAME in argument: $ARG" >&2
    exit 1
  fi
  # Check for duplicate VPC_SUBNET_NAME
  if [[ -n "${VPC_NAMES_SEEN[$VPC_SUBNET_NAME]}" ]]; then
    echo "Duplicate VPC subnet name detected: $VPC_SUBNET_NAME" >&2
    exit 1
  fi
  VPC_NAMES_SEEN[$VPC_SUBNET_NAME]=1
  if [[ -z "$VLAN" ]] || ! valid_vlan "$VLAN"; then
    echo "Invalid or missing VLAN in argument: $ARG" >&2
    exit 1
  fi
  if [[ "${#INTERFACES[@]}" -eq 0 ]]; then
    echo "At least one interface is required in argument: $ARG" >&2
    exit 1
  fi
  for ((IDX=0; IDX<${#INTERFACES[@]}; IDX++)); do
    IFACE="${INTERFACES[$IDX]}"
    ALIAS="${ALIASES[$IDX]}"
    if ! valid_interface "$IFACE"; then
      echo "Invalid interface: $IFACE in argument: $ARG" >&2
      exit 1
    fi
    if [[ -n "$ALIAS" ]]; then
      if ! valid_interface "$ALIAS"; then
        echo "Invalid interface alias: $ALIAS in argument: $ARG" >&2
        exit 1
      fi
      if [[ -n "${ALIAS_SEEN[$ALIAS]}" ]]; then
        echo "Duplicate interface alias detected: $ALIAS" >&2
        exit 1
      fi
      ALIAS_SEEN[$ALIAS]=1
    fi

    IFACE_NAME="${IFACE}"
    ip l set dev "${IFACE_NAME}" up || echo "warning: could not set interface ${IFACE_NAME} up" >&2
    set_mtu "${IFACE_NAME}"
    if [ "${VLAN}" -ne 0 ] ; then
        if [[ -n "$ALIAS" ]]; then
          IFACE_NAME="${ALIAS}"
        else
          IFACE_NAME="${IFACE}.${VLAN}"
          if ! valid_route_interface "${IFACE_NAME}"; then
            echo "Generated VLAN sub-interface name ${IFACE_NAME} exceeds the interface name length limit; provide an alias via i=${IFACE},<ALIAS> in argument: $ARG" >&2
            exit 1
          fi
        fi
        if ip link show "${IFACE_NAME}" >/dev/null 2>&1 ; then
            if ! iface_is_vlan_of "${IFACE_NAME}" "${IFACE}" "${VLAN}"; then
              echo "Interface ${IFACE_NAME} already exists and is not a VLAN ${VLAN} sub-interface of ${IFACE}; refusing to reuse it" >&2
              exit 1
            fi
        else
            ip l a link "${IFACE}" name "${IFACE_NAME}" type vlan id "${VLAN}" || echo "warning: could not create vlan interface ${IFACE_NAME}" >&2
        fi
        ip l set dev "${IFACE_NAME}" up || echo "warning: could not set interface ${IFACE_NAME} up" >&2
        set_mtu "${IFACE_NAME}"
    elif [[ -n "$ALIAS" ]]; then
      echo "Alias ${ALIAS} specified for interface ${IFACE} but VLAN is 0 (untagged); alias only applies to VLAN sub-interfaces" >&2
      exit 1
    fi

    # RoCE addresses may be attached by either the interface's physical name
    # or its alias (if it has one); both resolve to the same BGP session.
    ROCE_REF=""
    if [[ -n "$ALIAS" ]] && [[ -n "${ROCE_ADDR[$ALIAS]}" ]]; then
      ROCE_REF="$ALIAS"
    fi
    if [[ -n "${ROCE_ADDR[$IFACE]}" ]]; then
      if [[ -n "$ROCE_REF" ]]; then
        echo "RoCE interface ${IFACE} specified by both its name and its alias ${ALIAS}; use only one" >&2
        exit 1
      fi
      ROCE_REF="$IFACE"
    fi

    # By default the neighbor advertises the shared per-VPC route-map. If this
    # interface has a RoCE address, swap in a per-interface route-map that permits
    # both the VPC prefixes and that one RoCE /32, so the RoCE address is
    # advertised only on this interface's session.
    OUT_ROUTE_MAP="${VPC_SUBNET_NAME}"
    if [[ -n "$ROCE_REF" ]]; then
      if [[ -n "${ROCE_MATCHED[$ROCE_REF]}" ]]; then
        echo "RoCE interface ${ROCE_REF} is used by more than one VPC attachment; cannot determine a unique session" >&2
        exit 1
      fi
      ROCE_MATCHED[$ROCE_REF]=1
      ROCE_IP="${ROCE_ADDR[$ROCE_REF]}"
      OUT_ROUTE_MAP="roce-${ROCE_REF}-v${VLAN}"
      ROCE_CONFIG+="ip prefix-list ${OUT_ROUTE_MAP} permit ${ROCE_IP}
!
route-map ${OUT_ROUTE_MAP} permit 10
 match ip address prefix-list ${VPC_SUBNET_NAME}
route-map ${OUT_ROUTE_MAP} permit 20
 match ip address prefix-list ${OUT_ROUTE_MAP}
!
"
      ROCE_IFACE_CONFIG+="interface ${IFACE_NAME}
 ip address ${ROCE_IP}
!
"
      ROCE_NETWORK_CONFIG+="  network ${ROCE_IP}
"
    fi
    NEIGHBOR_CONFIG+=" neighbor ${IFACE_NAME} interface remote-as external
 neighbor ${IFACE_NAME} capability link-local
 neighbor ${IFACE_NAME} route-map ${OUT_ROUTE_MAP} out
"
  done
  if [[ "${#ADDRESSES[@]}" -eq 0 ]]; then
    echo "At least one address is required in argument: $ARG" >&2
    exit 1
  fi
  ROUTE_MAP_CONFIG+="route-map ${VPC_SUBNET_NAME} permit 10
 match ip address prefix-list ${VPC_SUBNET_NAME}
!
"
  for ADDR in "${ADDRESSES[@]}"; do
    if ! valid_ipv4_32 "$ADDR"; then
      echo "Invalid address: $ADDR in argument: $ARG (hint: must be IPv4 /32)" >&2
      exit 1
    fi
    VIP_CONFIG+=" ip address ${ADDR}
"
    NETWORK_CONFIG+="  network ${ADDR}
"
    ROUTE_MAP_CONFIG+="ip prefix-list ${VPC_SUBNET_NAME} permit ${ADDR}
"
  done
  ROUTE_MAP_CONFIG+="!
"
done

# Every --roce interface must correspond to a VPC interface, since the RoCE
# address rides that interface's existing VPC BGP session.
for IFACE in "${!ROCE_ADDR[@]}"; do
  if [[ -z "${ROCE_MATCHED[$IFACE]}" ]]; then
    echo "RoCE interface ${IFACE} does not correspond to any VPC interface; it must ride an existing VPC BGP session" >&2
    exit 1
  fi
done

for ARG in "${ROUTE_ARGS[@]}"; do
  PREFIX="${ARG%%:*}"
  REST="${ARG#*:}"

  IFACE=""
  DISTANCE=""

  IFS=':' read -ra PARTS <<< "$REST"
  for PART in "${PARTS[@]}"; do
    case "$PART" in
      i=*)
        IFACE="${PART#i=}"
        ;;
      d=*)
        DISTANCE="${PART#d=}"
        ;;
      *)
        echo "Unknown parameter: $PART" >&2
        exit 1
        ;;
    esac
  done

  if ! valid_ipv4_prefix "$PREFIX"; then
    echo "Invalid route prefix: $PREFIX in argument: $ARG" >&2
    exit 1
  fi
  if [[ -z "$IFACE" ]] || ! valid_route_interface "$IFACE"; then
    echo "Invalid or missing egress interface in route argument: $ARG" >&2
    exit 1
  fi
  if [[ -n "$DISTANCE" ]] && ! valid_distance "$DISTANCE"; then
    echo "Invalid administrative distance: $DISTANCE in argument: $ARG" >&2
    exit 1
  fi

  if ! ip link show "${IFACE}" >/dev/null 2>&1; then
    echo "Egress interface ${IFACE} does not exist for route: $ARG" >&2
    exit 1
  fi
  ip l set dev "${IFACE}" up || echo "warning: could not set interface ${IFACE} up" >&2

  ROUTE_LINE="ip route ${PREFIX} ${IFACE}"
  if [[ -n "$DISTANCE" ]]; then
    ROUTE_LINE+=" ${DISTANCE}"
  fi
  STATIC_ROUTE_CONFIG+="${ROUTE_LINE}
"
done

cat <<EOF > "${OUTPUT_FILE}"
${ROUTE_MAP_CONFIG}${ROCE_CONFIG}!
interface lo
${VIP_CONFIG}!
${ROCE_IFACE_CONFIG}${STATIC_ROUTE_CONFIG}router bgp ${ASN}
 no bgp ebgp-requires-policy
 bgp bestpath as-path multipath-relax
 timers bgp 3 9
${NEIGHBOR_CONFIG} address-family ipv4 unicast
  maximum-paths 4
${NETWORK_CONFIG}${ROCE_NETWORK_CONFIG} !
!
EOF
