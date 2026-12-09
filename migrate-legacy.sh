#!/bin/bash
# ============================================================================
#  migrate-legacy.sh — Atualiza um servidor do modelo antigo (sem ensure.sh) para
#  o atual SEM perder liberação, com checagens antes de mexer no firewall.
#
#  SIMULAÇÃO por padrão (não muda nada). Do Mac, para cada VM:
#    ssh -p 14396 root@IP 'bash -s' < migrate-legacy.sh                # simulação
#    ssh -p 14396 root@IP 'bash -s -- --aplicar' < migrate-legacy.sh   # migra
#
#  Opções:
#    --aplicar                    migra (só se todas as checagens passarem)
#    --aceitar-liberacao-geral    migra mesmo com uma liberação que abre o mundo
#                                 (0.0.0.0/1, /0...). Sem ela, a VM fica de fora.
#    --forcar                     migra mesmo se algum ramal/tronco conectado agora
#                                 ficaria bloqueado (NÃO use sem conferir a lista)
#
#  O que é preservado (ver migrate_legacy_config em lib/config.sh):
#    - troncos e IPs confiáveis;
#    - as redes liberadas que estão VALENDO hoje (allow_nets.applied: inclui as
#      faixas que o modelo antigo punha por padrão, como as da Meta), gravadas
#      explicitamente na configuração;
#    - IPs que o fail2ban nunca bane (ignoreip de cada jail) -> F2B_IGNORE_IPS;
#    - portas de gestão já fechadas para fora (ex.: 8088/8089) -> MGMT_PORTS.
#  O que sai: a cadeia SIP_GUARD e as listas antigas (br_ranges, sip_guard_allow,
#  issabel_whitelist). IPs dessas listas que não estão em nenhuma liberação são
#  mostrados no relatório e registrados em /var/log/sip-shield.log.
#
#  Cópia de tudo antes em /root/sip-shield-antes-<data>/ (com o comando para voltar).
#  Última linha: "RESULTADO ..." (para juntar o resultado da frota).
# ============================================================================
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
APLICAR=0; GERAL=0; FORCAR=0
for a in "$@"; do case "$a" in
    --aplicar) APLICAR=1 ;; --aceitar-liberacao-geral) GERAL=1 ;; --forcar) FORCAR=1 ;;
    *) echo "opção desconhecida: $a"; exit 1 ;;
esac; done
H=$(hostname); IP=$(hostname -I 2>/dev/null | awk '{print $1}')
res() { echo; echo "RESULTADO $H $IP $*"; exit "${RC:-0}"; }
[ "$(id -u)" = 0 ] || { RC=1; res "status=FALHOU motivo=rode-como-root"; }
command -v ipset >/dev/null && command -v iptables >/dev/null || { RC=1; res "status=FALHOU motivo=sem-ipset-ou-iptables"; }

echo "=== Migração do sip-shield: $H ($IP) $(date '+%F %T') $([ $APLICAR = 1 ] && echo APLICAR || echo SIMULAÇÃO)"

# ---------------------------------------------------------------- código novo
SRC=${SIP_SHIELD_SRC:-/root/sip-shield-novo}
if [ ! -f "$SRC/lib/ensure.sh" ]; then
    rm -rf "$SRC"
    git clone -q --depth 1 https://github.com/yeahgns/sip-shield "$SRC" 2>/dev/null \
        || { RC=1; res "status=FALHOU motivo=nao-baixou-o-codigo-do-github"; }
else
    git -C "$SRC" pull -q --ff-only 2>/dev/null || true
fi
echo "código novo: $SRC ($(git -C "$SRC" log --oneline -1 2>/dev/null))"
# Sem a conversão sem perdas no código baixado (patch ainda não enviado ao GitHub), não migra.
grep -q 'migrate_legacy_config' "$SRC/lib/config.sh" && grep -q 'SIP_GUARD' "$SRC/lib/geoip.sh" \
    || { RC=1; res "status=FALHOU motivo=codigo-do-github-sem-a-migracao-sem-perdas(envie-o-patch)"; }

# ---------------------------------------------------------------- estado atual
CONF=/etc/sip-shield/sip-shield.conf
if [ -f /opt/sip-shield/lib/ensure.sh ] && grep -qs ensure.sh /etc/cron.d/sip-shield && grep -qs '^SIP_SHIELD_COUNTRY=' "$CONF"; then
    VERSAO=nova
elif [ -d /opt/sip-shield ]; then VERSAO=antiga
else VERSAO=ausente; fi
echo "versão instalada: $VERSAO"

export SIP_SHIELD_COUNTRY=${SIP_SHIELD_COUNTRY:-BR}
# Lê a configuração do jeito que a versão nova vai ler (inclusive a conversão do formato antigo, só em memória).
# shellcheck disable=SC1091
source "$SRC/lib/config.sh"; load_config
NETS=$( { cat /etc/sip-shield/allow_nets.applied 2>/dev/null; printf '%s\n' $GEOIP_ALLOW_NETS; } \
    | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$' | awk '!seen[$0]++' | xargs)
echo "troncos:        ${TRUNK_IPS:-—}"
echo "IPs confiáveis: ${TRUSTED_IPS:-—}"
echo "redes liberadas valendo hoje: ${NETS:-—}"

GERAL_NETS=$(for n in $NETS; do b=${n#*/}; [ "$b" = "$n" ] && b=32; [ "$b" -lt 8 ] && echo "$n"; done | xargs)
[ -n "$GERAL_NETS" ] && echo "ATENÇÃO liberação que abre o mundo (GeoIP desligado na prática): $GERAL_NETS"

SOLTOS=""
for s in sip_guard_allow issabel_whitelist; do
    for x in $(ipset list "$s" 2>/dev/null | sed -n '/^Members:/,$p' | tail -n +2); do
        case " $TRUNK_IPS $TRUSTED_IPS $NETS " in *" $x "*|*" $x/32 "*) continue ;; esac
        SOLTOS="$SOLTOS $x($s)"
    done
done
[ -n "$SOLTOS" ] && echo "IPs soltos nas listas antigas (não passavam pelo GeoIP; saem com o modelo antigo):$SOLTOS"

F2B=$(grep -hsE '^[[:space:]]*ignoreip' /etc/fail2ban/jail.local /etc/fail2ban/jail.conf /etc/fail2ban/jail.d/*.conf /etc/fail2ban/jail.d/*.local 2>/dev/null \
      | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?' | grep -v '^127\.' | sort -u | xargs)
echo "fail2ban nunca bane: ${F2B:-—}"
iptables -S INPUT 2>/dev/null | grep -q -- '--match-set' && echo "GeoIP no firewall agora: sim" || echo "GeoIP no firewall agora: NÃO"

# ---------------------------------------------------------------- quem está conectado agora passaria?
CONTATOS=$( { asterisk -rx "sip show peers" 2>/dev/null | awk '$2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print $2}'
              asterisk -rx "pjsip show contacts" 2>/dev/null | grep -oE '@[0-9]+(\.[0-9]+){3}' | tr -d @
              asterisk -rx "sip show registry" 2>/dev/null | awk 'NR>1 {sub(/:.*/,"",$1); print $1}' | grep -E '^[0-9]+(\.[0-9]+){3}$'
            } | grep -vE '^(10\.|127\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' | sort -u)
echo "IPs conectados agora (ramais/troncos): $(echo $CONTATOS | wc -w)"

# shellcheck disable=SC1091
source "$SRC/lib/detect.sh"; source "$SRC/lib/geoip.sh"
GEOIP_DIR=$(mktemp -d)   # download de teste fora de /etc/sip-shield
BLOQ=""
if download_country_ranges >/dev/null 2>&1; then
    ipset destroy bvprevia 2>/dev/null
    { echo "create bvprevia hash:net family inet hashsize 4096 maxelem 131072"
      _valid_ranges "$GEOIP_DIR/allowed_ranges.txt" | sed 's/^/add bvprevia /'
      for n in $NETS; do echo "add bvprevia $n"; done
    } | ipset restore -! 2>/dev/null
    for c in $CONTATOS; do
        case " $TRUNK_IPS $TRUSTED_IPS " in *" $c "*) continue ;; esac
        ipset test bvprevia "$c" >/dev/null 2>&1 || BLOQ="$BLOQ $c"
    done
    ipset destroy bvprevia 2>/dev/null
    echo "faixas do país baixadas para o teste: $(_valid_ranges "$GEOIP_DIR/allowed_ranges.txt" | wc -l)"
else
    rm -rf "$GEOIP_DIR"; RC=1; res "status=FALHOU motivo=nao-baixou-a-lista-do-RIPE"
fi
rm -rf "$GEOIP_DIR"
[ -n "$BLOQ" ] && echo "ATENÇÃO ficariam BLOQUEADOS pelo GeoIP:$BLOQ" || echo "todos os IPs conectados agora continuam passando"

# ---------------------------------------------------------------- decisão
MOTIVO=""
[ "$VERSAO" = nova ] && MOTIVO="ja-esta-na-versao-nova"
[ -n "$GERAL_NETS" ] && [ $GERAL = 0 ] && MOTIVO="${MOTIVO:+$MOTIVO,}liberacao-geral($GERAL_NETS)"
[ -n "$BLOQ" ] && [ $FORCAR = 0 ] && MOTIVO="${MOTIVO:+$MOTIVO,}bloquearia($(echo $BLOQ | tr ' ' ','))"
EXTRA="soltos=$(echo $SOLTOS | tr ' ' ',')"
if [ "$MOTIVO" = "ja-esta-na-versao-nova" ]; then res "status=JA-NOVA $EXTRA"; fi
if [ -n "$MOTIVO" ]; then res "status=BLOQUEADO motivo=$MOTIVO $EXTRA"; fi
[ $APLICAR = 0 ] && res "status=PRONTO-PARA-MIGRAR $EXTRA"

# ---------------------------------------------------------------- cópia e migração
BK=/root/sip-shield-antes-$(date +%Y%m%d-%H%M%S); mkdir -p "$BK"; chmod 700 "$BK"
cp -a /etc/sip-shield "$BK/etc-sip-shield" 2>/dev/null
cp -a /opt/sip-shield "$BK/opt-sip-shield" 2>/dev/null
cp -a /etc/fail2ban "$BK/etc-fail2ban" 2>/dev/null
cp -p /etc/cron.d/sip-shield "$BK/" 2>/dev/null
cp -p /etc/sysconfig/iptables "$BK/sysconfig-iptables" 2>/dev/null
iptables-save > "$BK/iptables.save"; ipset save > "$BK/ipset.save"
cat > "$BK/VOLTAR.sh" << EOV
#!/bin/bash
# Volta ao estado de antes da migração ($(date '+%F %T')).
rm -rf /etc/sip-shield /opt/sip-shield; cp -a $BK/etc-sip-shield /etc/sip-shield; cp -a $BK/opt-sip-shield /opt/sip-shield
rm -rf /etc/fail2ban; cp -a $BK/etc-fail2ban /etc/fail2ban
cp -p $BK/sip-shield /etc/cron.d/sip-shield; cp -p $BK/sysconfig-iptables /etc/sysconfig/iptables
ipset restore -! < $BK/ipset.save; iptables-restore < $BK/iptables.save
systemctl restart fail2ban; rm -f /usr/local/bin/sip-shield
echo "Estado anterior restaurado."
EOV
chmod 700 "$BK/VOLTAR.sh"
echo "cópia de antes: $BK (para voltar: bash $BK/VOLTAR.sh)"

( cd "$SRC" && SIP_SHIELD_COUNTRY="$SIP_SHIELD_COUNTRY" bash install.sh ) > "$BK/install.log" 2>&1
IRC=$?
grep -E '^\[(\+|!|\*)\]' "$BK/install.log" | sed 's/^/  /' | head -40

# ---------------------------------------------------------------- conferência
source /opt/sip-shield/lib/config.sh; load_config; source /opt/sip-shield/lib/geoip.sh
PROB=""
[ $IRC = 0 ] || PROB="$PROB install.sh-saiu-$IRC"
_rules_already_ok || PROB="$PROB regra-geoip-fora-do-lugar"
[ "$(ipset_count)" -ge "$MIN_RANGES" ] || PROB="$PROB poucas-faixas($(ipset_count))"
grep -qs ensure.sh /etc/cron.d/sip-shield && grep -qs '^PATH=' /etc/cron.d/sip-shield || PROB="$PROB cron-sem-verificacao"
iptables -S SIP_GUARD >/dev/null 2>&1 && PROB="$PROB SIP_GUARD-ainda-existe"
for n in $NETS; do ipset test "$BR_IPSET" "${n%/32}" >/dev/null 2>&1 || PROB="$PROB rede-perdida($n)"; done
for c in $CONTATOS; do
    case " $TRUNK_IPS $TRUSTED_IPS " in *" $c "*) continue ;; esac
    ipset test "$BR_IPSET" "$c" >/dev/null 2>&1 || PROB="$PROB contato-bloqueado($c)"
done
if [ -n "$PROB" ]; then RC=2; res "status=MIGROU-COM-PROBLEMA problemas=$(echo $PROB | tr ' ' ',') voltar=$BK/VOLTAR.sh $EXTRA"; fi
res "status=MIGRADO faixas=$(ipset_count) voltar=$BK/VOLTAR.sh $EXTRA"
