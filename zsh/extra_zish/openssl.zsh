function pfxextract() {
    if [[ -z ${1:-} ]]; then
        print -u2 'usage: pfxextract <file>'
        return 1
    fi

    openssl pkcs12 -legacy -in "$1" -out "$1.pem" -nodes
}