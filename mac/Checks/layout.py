import json
import socket
import subprocess

with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as server:
    server.bind(('127.0.0.1', 0))
    server.settimeout(4)
    target = '127.0.0.1:%d' % server.getsockname()[1]
    with subprocess.Popen(['.build/checks/layout', target]) as test:
        for revision, offset in [(1, 0), (1, 1), (1, 0), (2, 0), (2, 1)]:
            data, peer = server.recvfrom(1200)
            request = json.loads(data)
            assert request['offset'] == offset
            zone = dict(zone=(revision-1)*2+offset, surface=0, x=0, y=0, w=10, h=10)
            request.update(type='layout', revision=revision, total=2, zones=[zone])
            if revision == 2: request["frameRGB"] = True
            server.sendto(json.dumps(request).encode(), peer)
        assert test.wait(timeout=4) == 0
