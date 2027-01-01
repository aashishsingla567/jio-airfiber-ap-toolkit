"""Host observations shared by both router CLIs."""

import platform
import re
import socket
import subprocess
import sys


def quic_probe(address, family):
    packet = bytearray(1200)
    packet[:23] = b"\xc0" + b"\x0a" * 4 + b"\x08" + b"\x01" * 8 + b"\x08" + b"\x11" * 8
    try:
        with socket.socket(family, socket.SOCK_DGRAM) as sock:
            sock.settimeout(1.2)
            sock.sendto(packet, (address, 443))
            sock.recvfrom(2048)
            return "UDP reply received"
    except socket.timeout:
        return "no reply (inconclusive)"
    except OSError as error:
        return f"unavailable ({error})"


def output(*cmd):
    result = subprocess.run(cmd, capture_output=True, text=True)
    return result.stdout if result.returncode == 0 else ""


def mac_network(ap):
    route = output("route", "-n", "get", "default")
    interface = re.search(r"interface:\s*(\S+)", route)
    gateway = re.search(r"gateway:\s*(\S+)", route)
    gateway6 = re.search(r"gateway:\s*(\S+)", output("route", "-n", "get", "-inet6", "default"))
    print("IPv4 default gateway:", gateway[1] if gateway else "unknown")
    print("IPv6 default gateway:", gateway6[1] if gateway6 else "none observed")
    if ap and gateway and gateway[1] == ap:
        print("WARNING: The AP is this host's default gateway.")
    if not interface:
        print("No default IPv4 interface. Cannot check DHCP leases.")
        return
    device = interface[1]
    for version, action, field in (("IPv4", "getpacket", "domain_name_server"),
                                   ("IPv6", "getv6packet", "DNS_SERVERS")):
        packet = output("ipconfig", action, device)
        dns = re.search(rf"^\s*{field}\b[^:\n]*:\s*([^\n]+)", packet, re.M)
        print(f"{device} DHCP {version} DNS:", dns[1] if dns else "unobserved")
    routers = [line for line in output("ndp", "-rn").splitlines() if f"if={device}," in line]
    print(f"IPv6 default routers observed on {device} ({len(routers)}):")
    for line in routers:
        print(line.strip())
    prefixes = [line.strip() for line in output("ndp", "-pn").splitlines()
                if re.match(r"^\s*[23][0-9a-f]{3}:", line, re.I)]
    print("Global IPv6 prefixes observed on this host:", ", ".join(prefixes) or "none observed")


if __name__ == "__main__":
    if platform.system() == "Darwin":
        mac_network(sys.argv[1] if len(sys.argv) > 1 else None)
    print("IPv4 UDP:443 probe:", quic_probe("1.1.1.1", socket.AF_INET))
    print("IPv6 UDP:443 probe:", quic_probe("2606:4700:4700::1111", socket.AF_INET6))
