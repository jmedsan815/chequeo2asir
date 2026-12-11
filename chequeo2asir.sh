#!/usr/bin/env bash
# =============================================================================
#  chequeo2asir.sh - Comprobación del examen práctico DHCP (Málaga CF)
#  Ciclo de ASIR - Módulo de Servicios de Red e Internet
#
#  Se ejecuta como root en cada máquina virtual del examen al terminar:
#     DHCP-MALAGA1, DHCP-MALAGA2, ROUTER-MALAGA y CLIENTE-MALAGA
#  Detecta el rol de la máquina por su IP (o se indica con -r) y genera un
#  informe con lo que está configurado y lo que falta de cada parte.
#
#  Uso:
#     bash chequeo2asir.sh                  (pregunta el nombre del alumno)
#     bash chequeo2asir.sh -n "Nombre Apellidos" [-r rol]
#     bash chequeo2asir.sh --verificar informe.txt   (para el profesor)
#     bash chequeo2asir.sh --servir [puerto]          (reparte el script a otras VMs)
#  Roles: servidor1 | servidor2 | router | cliente
#
#  El script SOLO LEE la configuración: no modifica nada en la máquina.
# =============================================================================

VERSION="1.0"
SAL="dhcp-malagacf-2asir"          # cambia este valor si quieres otro código de verificación

# --- Rutas (se pueden sobrescribir con variables de entorno para pruebas) ----
CONF_DHCPD="${CONF_DHCPD:-/etc/dhcp/dhcpd.conf}"
DEF_DHCPD="${DEF_DHCPD:-/etc/default/isc-dhcp-server}"
LEASES_DHCPD="${LEASES_DHCPD:-/var/lib/dhcp/dhcpd.leases}"
DEF_RELAY="${DEF_RELAY:-/etc/default/isc-dhcp-relay}"
CONF_DHCLIENT="${CONF_DHCLIENT:-/etc/dhcp/dhclient.conf}"
DIR_LEASES_CLI="${DIR_LEASES_CLI:-/var/lib/dhcp}"
NET_IFACES="${NET_IFACES:-/etc/network/interfaces}"
RESOLV="${RESOLV:-/etc/resolv.conf}"
SYSCTL_FILES="${SYSCTL_FILES:-/etc/sysctl.conf /etc/sysctl.d}"
NO_ROOT_CHECK="${NO_ROOT_CHECK:-0}"

# --- Datos del enunciado -------------------------------------------------------
SRV1=192.168.30.10; SRV2=192.168.30.20
R_SRV=192.168.30.1; R_DEP=192.168.10.1; R_PRE=192.168.20.1
FO_NAME="malaga-failover"

# =============================================================================
#  Utilidades de salida
# =============================================================================
if [ -t 1 ]; then V=$'\e[32m'; R=$'\e[31m'; A=$'\e[33m'; N=$'\e[1m'; Z=$'\e[0m'; else V=; R=; A=; N=; Z=; fi
INFORME=""
TOTAL_OK=0; TOTAL_FALLA=0; TOTAL_AVISO=0
declare -A P_OK P_TOT
FALLOS=()
PARTE_ACTUAL="General"

linea()   { INFORME+="$1"$'\n'; printf '%s\n' "$2"; }
titulo()  { linea "" ""; linea "=== $1 ===" "${N}=== $1 ===${Z}"; }
parte()   { PARTE_ACTUAL="$1"; titulo "$1"; }
info()    { linea "        $1" "        $1"; }
ok()      { TOTAL_OK=$((TOTAL_OK+1)); P_OK[$PARTE_ACTUAL]=$(( ${P_OK[$PARTE_ACTUAL]:-0}+1 )); P_TOT[$PARTE_ACTUAL]=$(( ${P_TOT[$PARTE_ACTUAL]:-0}+1 ))
            linea "[OK]    $1" "${V}[OK]${Z}    $1"; }
falla()   { FALLOS+=("$1"); TOTAL_FALLA=$((TOTAL_FALLA+1)); P_TOT[$PARTE_ACTUAL]=$(( ${P_TOT[$PARTE_ACTUAL]:-0}+1 ))
            linea "[FALLA] $1" "${R}[FALLA]${Z} $1"; }
aviso()   { TOTAL_AVISO=$((TOTAL_AVISO+1)); linea "[AVISO] $1" "${A}[AVISO]${Z} $1"; }
# chk "descripción" condición(0/1) [detalle si falla]
chk()     { if [ "$2" = 0 ]; then ok "$1"; else falla "$1${3:+  -> $3}"; fi; }

# =============================================================================
#  Utilidades de red y de parseo
# =============================================================================
ip2int() { local IFS=.; set -- $1; echo $(( ($1<<24) + ($2<<16) + ($3<<8) + $4 )); }
oct()    { echo "${1##*.}"; }

# Aplana un fichero con sintaxis ISC (dhcpd.conf / dhclient.conf):
# cada sentencia sale como  "contexto > contexto<TAB>sentencia"
aplanar() {
  [ -r "$1" ] || return 0
  awk '
  function limpia(s){ gsub(/[ \t\r\n]+/," ",s); sub(/^ /,"",s); sub(/ $/,"",s); return s }
  function ruta(  p,k){ p=""; for(k=1;k<=d;k++) p = p (k>1?" > ":"") ctx[k]; return p }
  { l=$0; o=""; q=0
    for(i=1;i<=length(l);i++){ c=substr(l,i,1); if(c=="\"") q=!q; if(c=="#" && !q) break; o=o c }
    buf=buf o " " }
  END{ d=0; s=""; q=0; np=0
    for(i=1;i<=length(buf);i++){ c=substr(buf,i,1)
      if(c=="\""){ q=!q; s=s c; continue }
      if(q){ s=s c; continue }
      if(c=="{"){ h=limpia(s); if(h=="pool"){ np++; h="pool#" np }; d++; ctx[d]=h; print ruta() "\t{}"; s=""; continue }
      if(c==";"){ t=limpia(s); if(t!="") print ruta() "\t" t; s=""; continue }
      if(c=="}"){ t=limpia(s); if(t!="") print ruta() "\t" t; s=""; if(d>0) d--; continue }
      s=s c }
  }' "$1"
}
# sentencias cuyo contexto cumple la regex
sent() { awk -F'\t' -v re="$2" '$1 ~ re && $2 != "{}" {print $2}' <<<"$1"; }
# contextos (bloques) que cumplen la regex
bloques() { awk -F'\t' -v re="$2" '$1 ~ re {print $1}' <<<"$1" | sort -u; }
escapa() { printf '%s' "$1" | sed 's/[][\.*^$/+?(){}|]/\\&/g'; }

# Lista de últimos octetos cubiertos por las sentencias "range" recibidas por stdin
octetos_rango() {
  while read -r _ a b c; do
    [ "$a" = "dynamic-bootp" ] && { a=$b; b=$c; }
    [ -z "$a" ] && continue; [ -z "$b" ] && b=$a
    seq "$(oct "$a")" "$(oct "$b")"
  done | sort -n -u | tr '\n' ' '
}
# Convierte "2-49 51-199" en lista de octetos
lista() { local t; for t in $1; do seq "${t%-*}" "${t#*-}"; done | sort -n -u | tr '\n' ' '; }
# Intersección de dos listas
interseccion() { comm -12 <(tr ' ' '\n' <<<"$1" | grep . | sort) <(tr ' ' '\n' <<<"$2" | grep . | sort) | sort -n | tr '\n' ' '; }
# Compacta "2 3 4 7" -> ".2-.4, .7"
compacta() {
  tr ' ' '\n' <<<"$1" | grep . | sort -n | awk '
    NR==1{a=$1;b=$1;next} $1==b+1{b=$1;next} {printf "%s%s", (o++?", ":""), (a==b?"."a:"."a"-."b); a=$1;b=$1}
    END{ if(NR) printf "%s%s", (o?", ":""), (a==b?"."a:"."a"-."b) }'
}

ipv4_de() { ip -4 -o addr show dev "$1" 2>/dev/null | awk '{print $4}' | head -1; }
servicio_activo() { systemctl is-active --quiet "$1" 2>/dev/null; }
paquete() { dpkg -s "$1" 2>/dev/null | grep -q '^Status: install ok installed'; }
hace_ping() { ping -c 2 -W 1 "$1" >/dev/null 2>&1; }
estatica() { cat "$NET_IFACES" "${NET_IFACES}.d"/* 2>/dev/null | grep -Eq "^[[:space:]]*iface[[:space:]]+$1[[:space:]]+inet[[:space:]]+static"; }
registros_dhcpd() {
  { journalctl -u isc-dhcp-server --no-pager -o short-iso 2>/dev/null
    grep -h 'dhcpd' /var/log/syslog /var/log/daemon.log 2>/dev/null; } | grep -v '^-- '
}

comprobar_ip() {   # interfaz ip_esperada
  local act; act=$(ipv4_de "$1")
  chk "IP de $1 = $2/24" "$([ "$act" = "$2/24" ]; echo $?)" "tiene ${act:-ninguna}"
  chk "Configuración estática de $1 en $NET_IFACES" "$(estatica "$1"; echo $?)"
}

# =============================================================================
#  Comprobaciones del SERVIDOR DHCP (rol servidor1 / servidor2)
# =============================================================================
opcion_subred() {   # FL red sentencia_regex -> valor encontrado (subred, si no global)
  local v
  v=$(sent "$1" "^(shared-network [^>]* > )?subnet $(escapa "$2") " | grep -E "^$3( |$)" | head -1)
  [ -z "$v" ] && v=$(sent "$1" '^$' | grep -E "^$3( |$)" | head -1)
  echo "$v"
}
comprobar_ambito() {  # FL nombre red gw dns dominio def max
  local FL=$1 nom=$2 red=$3 v
  if bloques "$FL" "subnet $(escapa "$red") netmask 255\.255\.255\.0" | grep -q .; then
    ok "Ámbito $nom declarado (subnet $red netmask 255.255.255.0)"
  else falla "Ámbito $nom declarado (subnet $red netmask 255.255.255.0)"; return; fi
  v=$(opcion_subred "$FL" "$red" "option routers")
  chk "$nom: puerta de enlace $4" "$([ "$v" = "option routers $4" ]; echo $?)" "${v:-no definida}"
  v=$(opcion_subred "$FL" "$red" "option domain-name-servers")
  chk "$nom: DNS $5" "$([ "$v" = "option domain-name-servers $5" ]; echo $?)" "${v:-no definido}"
  v=$(opcion_subred "$FL" "$red" "option domain-name")
  chk "$nom: dominio $6" "$([ "$v" = "option domain-name \"$6\"" ]; echo $?)" "${v:-no definido}"
  v=$(opcion_subred "$FL" "$red" "default-lease-time")
  chk "$nom: concesión por defecto $7 s ($(( $7/60 )) min)" "$([ "$v" = "default-lease-time $7" ]; echo $?)" "${v:-no definida}"
  v=$(opcion_subred "$FL" "$red" "max-lease-time")
  chk "$nom: concesión máxima $8 s ($(( $8/60 )) min)" "$([ "$v" = "max-lease-time $8" ]; echo $?)" "${v:-no definida}"
}

rol_servidor() {
  local yo=$1 otro=$2 tipo=$3 FL
  parte "Servicio y red ($tipo)"
  comprobar_ip ens18 "$yo"
  chk "Paquete isc-dhcp-server instalado" "$(paquete isc-dhcp-server; echo $?)"
  chk "Servicio isc-dhcp-server activo" "$(servicio_activo isc-dhcp-server; echo $?)"
  if [ -r "$CONF_DHCPD" ]; then ok "Existe $CONF_DHCPD"; else falla "Existe $CONF_DHCPD"; return; fi
  if command -v dhcpd >/dev/null 2>&1; then
    local t; t=$(dhcpd -t -cf "$CONF_DHCPD" 2>&1)
    chk "Sintaxis de dhcpd.conf correcta (dhcpd -t)" "$(dhcpd -t -cf "$CONF_DHCPD" >/dev/null 2>&1; echo $?)" "$(grep -iE 'error|line [0-9]' <<<"$t" | head -2 | tr '\n' ' ')"
  fi
  local ifs; ifs=$(. "$DEF_DHCPD" 2>/dev/null; echo "$INTERFACESv4")
  chk "INTERFACESv4 incluye ens18 ($DEF_DHCPD)" "$(grep -qw ens18 <<<"$ifs"; echo $?)" "INTERFACESv4=\"$ifs\""

  FL=$(aplanar "$CONF_DHCPD")

  parte "PARTE 1. Configuración básica"
  comprobar_ambito "$FL" "Área Deportiva" 192.168.10.0 "$R_DEP" 8.8.8.8 deportiva.malagacf.test 600 1200
  comprobar_ambito "$FL" "Área de Prensa" 192.168.20.0 "$R_PRE" 1.1.1.1 prensa.malagacf.test 300 600
  local rd rp mal
  rd=$(sent "$FL" '^(shared-network [^>]* > )?subnet 192\.168\.10\.0 ' | grep -E '^range ' | octetos_rango)
  rp=$(sent "$FL" '^(shared-network [^>]* > )?subnet 192\.168\.20\.0 ' | grep -E '^range ' | octetos_rango)
  if [ -z "${rd// }" ]; then falla "Área Deportiva: hay rango dinámico definido"; else
    info "Rango dinámico Deportiva: $(compacta "$rd")"
    mal=$(interseccion "$rd" "$(lista '1-20 100-100')")
    chk "Deportiva: no se asignan las 20 primeras IP (.1-.20) ni .100" "$([ -z "${mal// }" ]; echo $?)" "se asignan $(compacta "$mal")"
  fi
  if [ -z "${rp// }" ]; then falla "Área de Prensa: hay rango dinámico definido"; else
    info "Rango dinámico Prensa: $(compacta "$rp")"
    mal=$(interseccion "$rp" "$(lista '240-254 50-50')")
    chk "Prensa: no se asignan las 15 últimas IP (.240-.254) ni .50" "$([ -z "${mal// }" ]; echo $?)" "se asignan $(compacta "$mal")"
  fi

  parte "PARTE 3. Reservas"
  local h st mac_ok=1 cid_ok=1 nombre_mac="" conocido=1 nconocidos=0
  while read -r h; do
    [ -z "$h" ] && continue
    st=$(sent "$FL" "^$(escapa "$h")\$")
    if grep -q '^hardware ethernet ' <<<"$st" && grep -qx 'fixed-address 192.168.10.100' <<<"$st"; then mac_ok=0; nombre_mac=${h##*host }; fi
    if grep -Eq '^option dhcp-client-identifier .*PRENSA-MALAGA-01' <<<"$st" && grep -qx 'fixed-address 192.168.20.50' <<<"$st"; then
      cid_ok=0; grep -q '^hardware ethernet ' <<<"$st" && aviso "La reserva por Client Identifier también tiene 'hardware ethernet': entonces depende de la MAC"
    fi
    if ! grep -q '^fixed-address ' <<<"$st" && grep -Eq '^(hardware ethernet|option dhcp-client-identifier) ' <<<"$st"; then conocido=0; nconocidos=$((nconocidos+1)); fi
  done < <(bloques "$FL" '(^| > )host [^>]+$')
  chk "Reserva por MAC (hardware ethernet) con fixed-address 192.168.10.100" "$mac_ok"
  [ "$mac_ok" = 0 ] && ! grep -qi 'cuerpo' <<<"$nombre_mac" && aviso "La reserva por MAC se llama '$nombre_mac' (el enunciado habla de CUERPO-TECNICO)"
  chk "Reserva por Client Identifier \"PRENSA-MALAGA-01\" con fixed-address 192.168.20.50" "$cid_ok"

  parte "PARTE 4. Políticas de asignación (Prensa)"
  chk "Cliente conocido declarado (host sin fixed-address): $nconocidos" "$conocido"
  local p pst prg tipo_p conocidos="" desconocidos="" sinpol=""
  while read -r p; do
    [ -z "$p" ] && continue
    pst=$(sent "$FL" "^$(escapa "$p")\$")
    prg=$(grep -E '^range ' <<<"$pst" | octetos_rango)
    tipo_p="ninguna"
    if grep -Eqx 'allow known-clients|deny unknown-clients' <<<"$pst" && ! grep -qx 'allow unknown-clients' <<<"$pst"; then tipo_p="conocidos"; fi
    if grep -Eqx 'allow unknown-clients|deny known-clients' <<<"$pst" && ! grep -qx 'allow known-clients' <<<"$pst"; then tipo_p="desconocidos"; fi
    info "Pool ${p##*> } de Prensa: $(compacta "$prg")  (política: $tipo_p)"
    case $tipo_p in conocidos) conocidos+="$prg ";; desconocidos) desconocidos+="$prg ";; *) sinpol+="$prg ";; esac
  done < <(bloques "$FL" '^(shared-network [^>]* > )?subnet 192\.168\.20\.0 [^>]* > pool#[0-9]+$')
  conocidos=$(tr ' ' '\n' <<<"$conocidos" | grep . | sort -n -u | tr '\n' ' ')
  desconocidos=$(tr ' ' '\n' <<<"$desconocidos" | grep . | sort -n -u | tr '\n' ' ')
  chk "Pool de clientes conocidos = .200-.239 (allow known-clients / deny unknown-clients)" \
      "$([ "$conocidos" = "$(lista 200-239)" ]; echo $?)" "tiene ${conocidos:+$(compacta "$conocidos")}${conocidos:-nada}"
  chk "Pool de clientes desconocidos = .2-.49 y .51-.199 (allow unknown-clients / deny known-clients)" \
      "$([ "$desconocidos" = "$(lista '2-49 51-199')" ]; echo $?)" "tiene ${desconocidos:+$(compacta "$desconocidos")}${desconocidos:-nada}"
  local fuera; fuera=$(sent "$FL" '^(shared-network [^>]* > )?subnet 192\.168\.20\.0 [^>]*$' | grep -E '^range ' | octetos_rango)
  [ -n "${fuera// }${sinpol// }" ] && aviso "Prensa tiene rangos sin política de conocidos/desconocidos: $(compacta "$fuera $sinpol")"

  parte "PARTE 5. Failover ($tipo)"
  local fb fst esperado
  fb=$(bloques "$FL" "^failover peer \"$FO_NAME\"\$")
  if [ -z "$fb" ]; then falla "Declaración failover peer \"$FO_NAME\""; info "(Sin failover no se puede comprobar el resto de la parte 5)"
  else
    ok "Declaración failover peer \"$FO_NAME\""
    fst=$(sent "$FL" "^$(escapa "$fb")\$")
    [ "$tipo" = "principal" ] && esperado=primary || esperado=secondary
    chk "Este servidor es $esperado" "$(grep -qx "$esperado" <<<"$fst"; echo $?)"
    chk "address $yo" "$(grep -qx "address $yo" <<<"$fst"; echo $?)" "$(grep '^address' <<<"$fst")"
    chk "peer address $otro" "$(grep -qx "peer address $otro" <<<"$fst"; echo $?)" "$(grep '^peer address' <<<"$fst")"
    chk "port 647" "$(grep -qx 'port 647' <<<"$fst"; echo $?)" "$(grep '^port' <<<"$fst")"
    chk "peer port 647" "$(grep -qx 'peer port 647' <<<"$fst"; echo $?)" "$(grep '^peer port' <<<"$fst")"
    chk "max-response-delay 30" "$(grep -qx 'max-response-delay 30' <<<"$fst"; echo $?)" "$(grep '^max-response-delay' <<<"$fst")"
    chk "max-unacked-updates 10" "$(grep -qx 'max-unacked-updates 10' <<<"$fst"; echo $?)" "$(grep '^max-unacked-updates' <<<"$fst")"
    chk "load balance max seconds 3" "$(grep -qx 'load balance max seconds 3' <<<"$fst"; echo $?)" "$(grep '^load balance' <<<"$fst")"
    if [ "$tipo" = "principal" ]; then
      chk "mclt 120 (solo en el principal)" "$(grep -qx 'mclt 120' <<<"$fst"; echo $?)" "$(grep '^mclt' <<<"$fst")"
      chk "Balanceo 50 % (split 128 o hba)" "$(grep -Eq '^(split 128|hba )' <<<"$fst"; echo $?)" "$(grep -E '^(split|hba)' <<<"$fst" || echo 'no está')"
      grep -q '^hba ' <<<"$fst" && aviso "Usa hba en vez de split: revisa a mano que reparta un 50 %"
    else
      grep -Eq '^(mclt|split|hba) ' <<<"$fst" && falla "El secundario no debe llevar mclt ni split/hba"
    fi
    # cada pool con failover peer; ningún rango fuera de un pool
    local npool=0 nfo=0
    while read -r p; do [ -z "$p" ] && continue; npool=$((npool+1))
      sent "$FL" "^$(escapa "$p")\$" | grep -qx "failover peer \"$FO_NAME\"" && nfo=$((nfo+1))
    done < <(bloques "$FL" '^(shared-network [^>]* > )?subnet [^>]* > pool#[0-9]+$')
    chk "Todos los pools llevan failover peer \"$FO_NAME\" ($nfo de $npool)" "$([ "$npool" -gt 0 ] && [ "$nfo" = "$npool" ]; echo $?)"
    fuera=$(sent "$FL" '^(shared-network [^>]* > )?subnet [^>]*$' | grep -cE '^range ')
    chk "No hay rangos fuera de un pool (obligatorio con failover)" "$([ "$fuera" = 0 ]; echo $?)" "$fuera rango(s) fuera de pool"
    # mismos ámbitos/reservas/políticas: ya comprobados arriba en este servidor
    info "Ámbitos, reservas y políticas de este servidor: ver partes 1, 3 y 4 de este informe"

    # Estado en ejecución
    local reg ult
    reg=$(registros_dhcpd)
    chk "Conexión de failover establecida (TCP 647 con $otro)" "$(ss -tn 2>/dev/null | grep -E 'ESTAB' | grep -q ":647"; echo $?)"
    ult=$(grep -E "failover peer $FO_NAME: I move from" <<<"$reg" | tail -1 | sed -E 's/.* to ([a-z-]+).*/\1/')
    chk "Estado actual del failover: normal" "$([ "$ult" = normal ]; echo $?)" "último estado registrado: ${ult:-ninguno}"
    local hist; hist=$(grep -E "failover peer $FO_NAME: I move from" <<<"$reg" | sed -E 's/.*I move from ([a-z-]+) to ([a-z-]+).*/\1>\2/' | tr '\n' ' ')
    [ -n "$hist" ] && info "Historial de estados: $hist"
    if [ "$tipo" = "secundario" ]; then
      chk "El registro muestra la caída del principal y la vuelta a normal" \
          "$(grep -Eq 'normal>communications-interrupted.*(communications-interrupted|recover[a-z-]*|partner-down)>normal' <<<"$hist"; echo $?)"
    fi
    if [ "$tipo" = "secundario" ]; then
      local acks
      acks=$(awk -v fo="$FO_NAME" '
        $0 ~ "failover peer " fo ": I move from" { st=$0; sub(/.* to /,"",st); sub(/[^a-z-].*/,"",st) }
        /DHCPACK on / && (st=="communications-interrupted" || st=="partner-down") { n++ }
        END{ print n+0 }' <<<"$reg")
      chk "DHCP-MALAGA2 concedió IP mientras el principal estaba caído (DHCPACK: $acks)" "$([ "$acks" -gt 0 ]; echo $?)"
    fi
  fi

  parte "Evidencias de concesiones (informativo)"
  if [ -r "$LEASES_DHCPD" ]; then
    local ips; ips=$(awk '/^lease /{print $2}' "$LEASES_DHCPD" | sort -u)
    info "IP concedidas en Deportiva: $(grep -c '^192\.168\.10\.' <<<"$ips")   en Prensa: $(grep -c '^192\.168\.20\.' <<<"$ips")"
    local k u; k=$(grep '^192\.168\.20\.' <<<"$ips" | awk -F. '$4>=200 && $4<=239' | tr '\n' ' ')
    u=$(grep '^192\.168\.20\.' <<<"$ips" | awk -F. '$4>=2 && $4<=199 && $4!=50' | tr '\n' ' ')
    info "Prensa, pool de conocidos: ${k:-ninguna}"
    info "Prensa, pool de desconocidos: ${u:-ninguna}"
  else info "No se encuentra $LEASES_DHCPD"; fi
}

# =============================================================================
#  ROUTER
# =============================================================================
rol_router() {
  parte "Red del router"
  comprobar_ip ens18 "$R_SRV"; comprobar_ip ens19 "$R_DEP"; comprobar_ip ens20 "$R_PRE"

  parte "PARTE 2. DHCP Relay y encaminamiento"
  local fw; fw=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)
  chk "Encaminamiento IPv4 activo ahora (net.ipv4.ip_forward = 1)" "$([ "$fw" = 1 ]; echo $?)" "vale ${fw:-?}"
  local pf; pf=$(grep -RhsE '^[[:space:]]*net\.ipv4\.ip_forward[[:space:]]*=[[:space:]]*1' $SYSCTL_FILES 2>/dev/null | head -1)
  chk "Encaminamiento persistente (sysctl.conf o sysctl.d)" "$([ -n "$pf" ]; echo $?)"
  chk "Paquete isc-dhcp-relay instalado" "$(paquete isc-dhcp-relay; echo $?)"
  chk "Servicio isc-dhcp-relay activo" "$(servicio_activo isc-dhcp-relay; echo $?)"
  if [ -r "$DEF_RELAY" ]; then
    local S I O; S=$(. "$DEF_RELAY"; echo "$SERVERS"); I=$(. "$DEF_RELAY"; echo "$INTERFACES"); O=$(. "$DEF_RELAY"; echo "$OPTIONS")
    info "SERVERS=\"$S\"  INTERFACES=\"$I\"  OPTIONS=\"$O\""
    chk "SERVERS incluye DHCP-MALAGA1 ($SRV1)" "$(grep -qw "$SRV1" <<<"$S"; echo $?)"
    chk "INTERFACES incluye ens19 (Deportiva)" "$(grep -qw ens19 <<<"$I$O"; echo $?)"
    chk "INTERFACES incluye ens20 (Prensa)" "$(grep -qw ens20 <<<"$I$O"; echo $?)"
    grep -qw ens18 <<<"$I$O" || aviso "INTERFACES no incluye ens18 (la red de los servidores): las respuestas pueden no llegar al relay"
    PARTE_ACTUAL="PARTE 5. Failover (router)"; titulo "$PARTE_ACTUAL"
    chk "SERVERS incluye también DHCP-MALAGA2 ($SRV2)" "$(grep -qw "$SRV2" <<<"$S"; echo $?)"
  else falla "Existe $DEF_RELAY"; fi
  PARTE_ACTUAL="PARTE 2. DHCP Relay y encaminamiento"; titulo "Conectividad desde el router"
  chk "Ping a DHCP-MALAGA1 ($SRV1)" "$(hace_ping $SRV1; echo $?)"
  if hace_ping $SRV2; then info "Ping a DHCP-MALAGA2 ($SRV2): responde"; else aviso "DHCP-MALAGA2 ($SRV2) no responde al ping"; fi
  local proc; proc=$(pgrep -a dhcrelay 2>/dev/null | head -1); [ -n "$proc" ] && info "Proceso: $proc"
}

# =============================================================================
#  CLIENTE
# =============================================================================
rol_cliente() {
  parte "Red del cliente"
  chk "ens18 configurada por DHCP en $NET_IFACES" \
      "$(cat "$NET_IFACES" "${NET_IFACES}.d"/* 2>/dev/null | grep -Eq '^[[:space:]]*iface[[:space:]]+ens18[[:space:]]+inet[[:space:]]+dhcp'; echo $?)"
  local ipa gw dns dom area=""
  ipa=$(ipv4_de ens18); gw=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
  dns=$(awk '/^nameserver/{print $2}' "$RESOLV" 2>/dev/null | tr '\n' ' ')
  dom=$(awk '/^(search|domain)/{print $2; exit}' "$RESOLV" 2>/dev/null)
  info "Ahora: IP ${ipa:-ninguna}, puerta de enlace ${gw:-ninguna}, DNS ${dns:-ninguno}, dominio ${dom:-ninguno}"
  case $ipa in 192.168.10.*) area=Deportiva;; 192.168.20.*) area=Prensa;; esac
  info "El cliente está ahora en el Área ${area:-desconocida}"

  # Historial de concesiones del cliente (sirve como evidencia de las dos áreas)
  local f; f=$(ls -t "$DIR_LEASES_CLI"/dhclient*.leases 2>/dev/null | tr '\n' ' ')
  local H=""
  [ -n "$f" ] && H=$(cat $f 2>/dev/null | awk '
    /^lease/{a=r=d=n=s=""}
    /fixed-address/{a=$2} /option routers/{r=$3} /option domain-name-servers/{d=$3}
    /option domain-name /{n=$3} /dhcp-server-identifier/{s=$3}
    /^}/{gsub(/[;"]/,"",a);gsub(/[;"]/,"",r);gsub(/[;"]/,"",d);gsub(/[;"]/,"",n);gsub(/[;"]/,"",s); if(a!="") print a, r, d, n, s}' | sort -u)
  # Se guarda lo visto en cada ejecución: así el informe final recoge todas las pruebas
  local HIST="${HIST_CLI:-/root/.chequeo2asir-cliente.historial}"
  [ -n "$H" ] && { touch "$HIST" 2>/dev/null && printf '%s\n' "$H" >> "$HIST"; }
  [ -r "$HIST" ] && H=$( { printf '%s\n' "$H"; cat "$HIST"; } | grep . | sort -u)
  info "Ejecuciones previas del script en este cliente: $( [ -r "$HIST" ] && ls -l --time-style=+%H:%M "$HIST" | awk '{print "última "$6}' || echo ninguna)"
  parte "PARTE 2. Configuración obtenida en cada área"
  [ -z "$H" ] && info "No hay concesiones guardadas en $DIR_LEASES_CLI"
  chk "Concesión válida en Deportiva (192.168.10.x, gw $R_DEP, DNS 8.8.8.8, deportiva.malagacf.test)" \
      "$(grep -Eq "^192\.168\.10\.[0-9]+ $R_DEP 8\.8\.8\.8 deportiva\.malagacf\.test" <<<"$H"; echo $?)"
  chk "Concesión válida en Prensa (192.168.20.x, gw $R_PRE, DNS 1.1.1.1, prensa.malagacf.test)" \
      "$(grep -Eq "^192\.168\.20\.[0-9]+ $R_PRE 1\.1\.1\.1 prensa\.malagacf\.test" <<<"$H"; echo $?)"
  if [ -n "$gw" ]; then chk "Ping a la puerta de enlace ($gw)" "$(hace_ping "$gw"; echo $?)"; fi
  chk "Conectividad con el servidor DHCP-MALAGA1 ($SRV1)" "$(hace_ping $SRV1; echo $?)"

  parte "PARTE 3. Configuración de dhclient.conf"
  local FL; FL=$(aplanar "$CONF_DHCLIENT")
  local todas; todas=$(sent "$FL" '.*')
  chk "send dhcp-client-identifier \"PRENSA-MALAGA-01\"" "$(grep -Eqx 'send dhcp-client-identifier "PRENSA-MALAGA-01"' <<<"$todas"; echo $?)" "$(grep '^send dhcp-client-identifier' <<<"$todas" || echo 'no está (¿quedó cambiado por la parte 4?)')"
  chk "send host-name \"prensa-malaga\"" "$(grep -Eqx 'send host-name "prensa-malaga"' <<<"$todas"; echo $?)" "$(grep '^send host-name' <<<"$todas" || echo 'no está')"
  local req; req=$(grep -E '^(also )?request ' <<<"$todas" | tr ',' ' ' | tr '\n' ' ')
  local o; for o in subnet-mask routers domain-name-servers domain-name; do
    chk "request incluye $o" "$(grep -qw -- "$o" <<<"$req"; echo $?)"
  done
  chk "timeout 20" "$(grep -qx 'timeout 20' <<<"$todas"; echo $?)" "$(grep '^timeout' <<<"$todas" || echo 'no está')"
  chk "Se ha recibido alguna vez la reserva 192.168.20.50 (Client Identifier)" "$(grep -q '^192\.168\.20\.50 ' <<<"$H"; echo $?)"
  if grep -q '^192\.168\.10\.100 ' <<<"$H"; then info "Este cliente ha recibido 192.168.10.100 (reserva por MAC)"; else
    info "Este cliente no ha recibido 192.168.10.100: la reserva por MAC se valida en el servidor"; fi

  parte "PARTE 4. Clientes conocidos y desconocidos"
  chk "Concesión del pool de conocidos (192.168.20.200-239)" "$(awk '{split($1,a,".")} a[3]==20 && a[4]>=200 && a[4]<=239 {f=1} END{exit !f}' <<<"$H"; echo $?)"
  chk "Concesión del pool de desconocidos (192.168.20.2-49 / 51-199)" "$(awk '{split($1,a,".")} a[3]==20 && a[4]>=2 && a[4]<=199 && a[4]!=50 {f=1} END{exit !f}' <<<"$H"; echo $?)"

  parte "PARTE 5. Failover visto desde el cliente"
  chk "Alguna concesión entregada por DHCP-MALAGA2 ($SRV2)" "$(awk -v s="$SRV2" '$5==s{f=1} END{exit !f}' <<<"$H"; echo $?)"
  if hace_ping $SRV2; then info "Ping a DHCP-MALAGA2 ($SRV2): responde"; else aviso "DHCP-MALAGA2 ($SRV2) no responde al ping"; fi

  titulo "Concesiones guardadas en el cliente (IP gw DNS dominio servidor)"
  while read -r l; do [ -n "$l" ] && info "$l"; done <<<"$H"
}

# =============================================================================
#  Modo reparto: sirve el script por HTTP para que el resto de VMs lo descarguen
#  (pensado para ROUTER-MALAGA, que está conectado a las tres redes)
# =============================================================================
if [ "$1" = "--servir" ]; then
  PUERTO=${2:-8000}
  DIR=$(mktemp -d) && cp "$0" "$DIR/chequeo2asir.sh" || exit 1   # solo se sirve el script, nada más
  echo "Sirviendo chequeo2asir.sh por el puerto $PUERTO. En las otras VMs ejecuta:"
  for i in $(ip -4 -o addr show 2>/dev/null | awk '$2!="lo"{sub(/\/.*/,"",$4); print $4}'); do
    echo "    wget http://$i:$PUERTO/chequeo2asir.sh"
  done
  echo "(usa la IP del router que esté en la misma red que la VM). Ctrl+C para terminar."
  cd "$DIR" || exit 1
  if command -v python3 >/dev/null 2>&1; then exec python3 -m http.server "$PUERTO"
  else echo "No está python3 en esta máquina: instala python3 o usa otro método del LEEME."; exit 1; fi
fi

# =============================================================================
#  Verificación del código (profesor)
# =============================================================================
if [ "$1" = "--verificar" ]; then
  [ -r "$2" ] || { echo "Uso: $0 --verificar informe.txt"; exit 1; }
  cod=$(grep '^Código de verificación: ' "$2" | awk '{print $4}')
  calc=$( { grep -v '^Código de verificación: ' "$2"; echo "$SAL"; } | sha256sum | cut -c1-16)
  if [ "$cod" = "$calc" ]; then echo "Informe ÍNTEGRO (código $cod)"; exit 0; else echo "Informe MODIFICADO o incompleto (esperado $calc, trae ${cod:-ninguno})"; exit 2; fi
fi

# =============================================================================
#  Programa principal
# =============================================================================
ALUMNO=""; ROL=""
while [ $# -gt 0 ]; do
  case $1 in
    -n) ALUMNO=$2; shift 2;;
    -r) ROL=$2; shift 2;;
    -h|--help) sed -n '2,21p' "$0"; exit 0;;
    *) echo "Opción desconocida: $1"; exit 1;;
  esac
done
if [ "$NO_ROOT_CHECK" != 1 ] && [ "$(id -u)" != 0 ]; then
  echo "Ejecuta el script como root:  su -   y después   bash $0"; exit 1
fi
if [ -z "$ALUMNO" ]; then read -r -p "Nombre y apellidos del alumno: " ALUMNO; fi
if [ -z "$ROL" ]; then
  case $(ipv4_de ens18) in
    $SRV1/*) ROL=servidor1;; $SRV2/*) ROL=servidor2;; $R_SRV/*) ROL=router;;
    192.168.10.*|192.168.20.*|"") ROL=cliente;;
    *) ROL=cliente;;
  esac
  [ -n "$(ipv4_de ens19)" ] && [ -n "$(ipv4_de ens20)" ] && ROL=router
fi
case $ROL in
  servidor1) NOMBRE_ROL="DHCP-MALAGA1 (servidor principal)";;
  servidor2) NOMBRE_ROL="DHCP-MALAGA2 (servidor secundario)";;
  router)    NOMBRE_ROL="ROUTER-MALAGA";;
  cliente)   NOMBRE_ROL="CLIENTE-MALAGA";;
  *) echo "Rol no válido: $ROL (servidor1, servidor2, router, cliente)"; exit 1;;
esac

FECHA=$(date '+%Y-%m-%d %H:%M:%S')
linea "INFORME chequeo2asir v$VERSION - Examen práctico DHCP Málaga CF" "${N}INFORME chequeo2asir v$VERSION - Examen práctico DHCP Málaga CF${Z}"
linea "Alumno:   $ALUMNO" "Alumno:   $ALUMNO"
linea "Máquina:  $NOMBRE_ROL   (hostname: $(hostname))" "Máquina:  $NOMBRE_ROL   (hostname: $(hostname))"
linea "Fecha:    $FECHA" "Fecha:    $FECHA"
linea "Red:      $(ip -4 -o addr show 2>/dev/null | awk '$2!="lo"{printf "%s=%s  ", $2, $4}')" "Red:      $(ip -4 -o addr show 2>/dev/null | awk '$2!="lo"{printf "%s=%s  ", $2, $4}')"
linea "MAC ens18: $(cat /sys/class/net/ens18/address 2>/dev/null)" "MAC ens18: $(cat /sys/class/net/ens18/address 2>/dev/null)"

case $ROL in
  servidor1) rol_servidor "$SRV1" "$SRV2" principal;;
  servidor2) rol_servidor "$SRV2" "$SRV1" secundario;;
  router)    rol_router;;
  cliente)   rol_cliente;;
esac

titulo "RESUMEN"
while read -r k; do
  [ -z "$k" ] && continue
  linea "  $k: ${P_OK[$k]:-0} de ${P_TOT[$k]} comprobaciones correctas" "  $k: ${P_OK[$k]:-0} de ${P_TOT[$k]} comprobaciones correctas"
done < <(for k in "${!P_TOT[@]}"; do echo "$k"; done | sort)
linea "  TOTAL: $TOTAL_OK correctas, $TOTAL_FALLA fallos, $TOTAL_AVISO avisos" "${N}  TOTAL: $TOTAL_OK correctas, $TOTAL_FALLA fallos, $TOTAL_AVISO avisos${Z}"

COD=$(printf '%s%s\n' "$INFORME" "$SAL" | sha256sum | cut -c1-16)
linea "Código de verificación: $COD" "${N}Código de verificación: $COD${Z}"

DESTINO_DIR=/root
[ -n "$SUDO_USER" ] && DESTINO_DIR=$(getent passwd "$SUDO_USER" | cut -d: -f6)
[ -w "$DESTINO_DIR" ] || DESTINO_DIR=$(pwd)
FICH="$DESTINO_DIR/informe-chequeo2asir-$ROL-$(hostname)-$(date +%Y%m%d-%H%M).txt"
printf '%s' "$INFORME" > "$FICH" && echo && echo "Informe completo guardado en: $FICH"

# Pantalla final de resumen, pensada para hacer una captura
if [ -t 0 ] && [ -t 1 ]; then
  echo; read -r -p "Pulsa Intro para ver la pantalla de resumen (para la captura)... " _
  clear
fi
echo "${N}chequeo2asir v$VERSION | $NOMBRE_ROL | $(hostname)${Z}"
echo "Alumno: $ALUMNO   Fecha: $FECHA"
echo "------------------------------------------------------------------------"
if [ ${#FALLOS[@]} -eq 0 ]; then echo "${V}Sin fallos${Z}"; else
  echo "Fallos (${#FALLOS[@]}):"
  for i in "${!FALLOS[@]}"; do [ "$i" -ge 14 ] && { echo "  ... y $(( ${#FALLOS[@]} - 14 )) más (ver informe completo)"; break; }
    printf '  %s- %s%s\n' "$R" "${FALLOS[$i]}" "$Z"; done
fi
echo "------------------------------------------------------------------------"
while read -r k; do [ -n "$k" ] && echo "  $k: ${P_OK[$k]:-0}/${P_TOT[$k]}"; done < <(for k in "${!P_TOT[@]}"; do echo "$k"; done | sort)
echo "${N}  TOTAL: $TOTAL_OK correctas, $TOTAL_FALLA fallos, $TOTAL_AVISO avisos${Z}"
echo "${N}Código de verificación: $COD${Z}"
echo "Informe: $FICH"
