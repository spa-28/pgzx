#include "postgres.h"
#include <sys/socket.h>
#include "varatt.h"
#include "utils/inet.h"

bool
pgzx_network_decode(const void *source, unsigned char *family,
                    unsigned char *bits, unsigned char address[16])
{
    const inet *value = source;
    Size payload;
    Size address_size;

    if (value == NULL)
        return false;
    payload = VARSIZE_ANY_EXHDR(value);
    if (payload < offsetof(inet_struct, ipaddr))
        return false;

    if (ip_family(value) == PGSQL_AF_INET)
    {
        *family = 4;
        address_size = 4;
    }
    else if (ip_family(value) == PGSQL_AF_INET6)
    {
        *family = 6;
        address_size = 16;
    }
    else
        return false;

    if (ip_bits(value) > address_size * 8 ||
        payload < offsetof(inet_struct, ipaddr) + address_size)
        return false;

    *bits = ip_bits(value);
    memcpy(address, ip_addr(value), address_size);
    return true;
}

void *
pgzx_network_encode(unsigned char family, unsigned char bits,
                    const unsigned char address[16])
{
    inet *value;
    Size address_size;

    if (family == 4)
    {
        if (bits > 32)
            return NULL;
        address_size = 4;
    }
    else if (family == 6)
    {
        if (bits > 128)
            return NULL;
        address_size = 16;
    }
    else
        return NULL;

    value = palloc0(VARHDRSZ + offsetof(inet_struct, ipaddr) + address_size);
    ip_family(value) = family == 4 ? PGSQL_AF_INET : PGSQL_AF_INET6;
    ip_bits(value) = bits;
    memcpy(ip_addr(value), address, address_size);
    SET_INET_VARSIZE(value);
    return value;
}
