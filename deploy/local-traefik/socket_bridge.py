import socket
import threading

def client_thread(c):
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect('/var/run/docker.sock')
        def forward(src, dst, is_req):
            while True:
                data = src.recv(4096)
                if not data:
                    break
                if is_req:
                    data = data.replace(b'/v1.24/', b'/v1.41/')
                dst.sendall(data)
        t1 = threading.Thread(target=forward, args=(c, s, True), daemon=True)
        t2 = threading.Thread(target=forward, args=(s, c, False), daemon=True)
        t1.start()
        t2.start()
        t1.join()
        t2.join()
    except Exception:
        pass
    finally:
        c.close()

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(('0.0.0.0', 2375))
srv.listen(50)
while True:
    conn, _ = srv.accept()
    threading.Thread(target=client_thread, args=(conn,), daemon=True).start()
