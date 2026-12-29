"""Opt-in live smoke test. Run while other Taildeck routing sessions are off."""
import json, socket, subprocess, threading, time, uuid, pathlib, select
router = pathlib.Path(__file__).parent / "build/release/TailDeck.app/Contents/MacOS/router"

def exact(c, n):
    return c.recv(n, socket.MSG_WAITALL)

def echo(listener):
    for _ in range(2):
        with listener.accept()[0] as c:
            c.settimeout(5)
            assert exact(c, 3) == b"\x05\x01\x00"
            c.sendall(b"\x05\x00")
            assert exact(c, 10) == b"\x05\x01\x00\x01"+socket.inet_aton("100.64.0.7")+(8080).to_bytes(2,'big')
            c.sendall(b"\x05\x00\x00\x01"+bytes(6))
            c.sendall(exact(c,4))

def test():
    short="probe-"+uuid.uuid4().hex[:12]
    name=short+".taildeck.internal"
    with socket.socket() as listener:
        listener.bind(("127.0.0.1",0))
        listener.listen()
        listener.settimeout(10)
        port=listener.getsockname()[1]
        process=subprocess.Popen([str(router)],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
        try:
            process.stdin.write(json.dumps({"names":{name:{"IP":"100.64.0.7","Port":port}},"direct":{f"100.64.0.{n}":port for n in range(7,27)}})+"\n")
            process.stdin.flush()
            assert select.select([process.stdout],[],[],10)[0] and json.loads(process.stdout.readline())=={}
            for _ in range(30):
                if name in subprocess.check_output(["scutil","--dns"],text=True):break
                time.sleep(.1)
            else: raise RuntimeError("macOS did not install temporary DNS")
            ip=socket.gethostbyname(name)
            assert ip.startswith("198.19.")
            short_ip=socket.gethostbyname(short)
            assert short_ip==ip, f"short name resolved to {short_ip}, want {ip}"
            threading.Thread(target=echo,args=(listener,),daemon=True).start()
            with socket.create_connection((ip,8080),timeout=5) as c:
                c.sendall(b"test")
                assert exact(c,4)==b"test"
            with socket.create_connection(("100.64.0.7",8080),timeout=5) as c:
                c.sendall(b"ipok")
                assert exact(c,4)==b"ipok"
        finally:
            process.stdin.close()
            process.wait(timeout=6)
        for _ in range(80):
            dns=subprocess.check_output(["scutil","--dns"],text=True)
            if name not in dns and "taildeck.internal" not in dns:break
            time.sleep(.1)
        else: raise RuntimeError("stale DNS after close")
        routes=subprocess.check_output(["netstat","-rn","-f","inet"],text=True)
        assert not any(f"100.64.0.{n} " in routes for n in range(7,27)), "stale direct host route after close"
        print("DNS, short name, direct IP, TCP and cleanup passed")

if __name__=="__main__":
    test()
    # The second run fails if the helper is still cleaning up after the first.
    test()
