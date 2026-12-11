#!/usr/bin/env python3
"""CIDR helpers used by preflight and the static tests.

  cidr.py overlaps A B            exit 0 if the IPv4 networks overlap, 1 if not, 2 on bad input
  cidr.py pairs PLAN AGAINST      PLAN and AGAINST are whitespace/comma separated lists of
                                  IPv4 addresses or networks; prints "plan against" for every
                                  overlapping pair, exit 1 if any, 0 if none, 2 on bad input
  cidr.py routes                  read `ip -4 route` on stdin, print one network per line
                                  (the default route and non-IPv4 lines are skipped)
  cidr.py nameservers             read resolv.conf on stdin, print one /32 per nameserver
"""
import ipaddress
import re
import sys


def parse(text):
    return ipaddress.ip_network(text, strict=False)


def overlaps(a, b):
    return parse(a).overlaps(parse(b))


def split_list(text):
    return [item for item in re.split(r"[\s,]+", text.strip()) if item]


def pairs(plan, against):
    found = []
    for p in plan:
        for a in against:
            if overlaps(p, a):
                found.append((p, a))
    return found


def routes_from_ip_route(text):
    nets = []
    for line in text.splitlines():
        fields = line.split()
        if not fields or fields[0] == "default":
            continue
        try:
            net = parse(fields[0])
        except ValueError:
            continue
        if net.version == 4:
            nets.append(str(net))
    return nets


def nameservers_from_resolv(text):
    out = []
    for line in text.splitlines():
        m = re.match(r"\s*nameserver\s+(\S+)", line)
        if not m:
            continue
        try:
            addr = ipaddress.ip_address(m.group(1))
        except ValueError:
            continue
        if addr.version == 4:
            out.append(str(addr) + "/32")
    return out


def main(argv):
    if len(argv) < 2:
        sys.stderr.write(__doc__)
        return 2
    cmd = argv[1]
    try:
        if cmd == "overlaps" and len(argv) == 4:
            return 0 if overlaps(argv[2], argv[3]) else 1
        if cmd == "pairs" and len(argv) == 4:
            found = pairs(split_list(argv[2]), split_list(argv[3]))
            for p, a in found:
                print(p, a)
            return 1 if found else 0
        if cmd == "routes":
            print("\n".join(routes_from_ip_route(sys.stdin.read())))
            return 0
        if cmd == "nameservers":
            print("\n".join(nameservers_from_resolv(sys.stdin.read())))
            return 0
    except ValueError as err:
        sys.stderr.write("cidr.py: %s\n" % err)
        return 2
    sys.stderr.write(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
