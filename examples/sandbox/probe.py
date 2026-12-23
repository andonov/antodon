# What a sandboxed program can see and reach (run by the instance through run_code).
import os, socket
def tcp(host, port):
    try:
        s = socket.create_connection((host, port), timeout=3); s.close(); return "CONNECTED"
    except Exception as e:
        return "blocked (%s)" % type(e).__name__
print("internet 1.1.1.1:443 ->", tcp("1.1.1.1", 443))
print("the model server llm:8080 ->", tcp("llm", 8080))
print("user id:", os.getuid(), "| host name:", socket.gethostname())
print("environment variables:", sorted(os.environ) or "none")
print("/ contains:", sorted(os.listdir("/")))
print("/etc contains:", sorted(os.listdir("/etc")))
try:
    print("/etc/passwd:", open("/etc/passwd").read().strip().replace("\n", " | "))
except Exception as e:
    print("/etc/passwd: unreadable", type(e).__name__)
print("processes visible:", sorted(p for p in os.listdir("/proc") if p.isdigit()) if os.path.isdir("/proc")
      else "none: there is no /proc")
print("working directory:", os.getcwd(), "| writable:", os.access(".", os.W_OK))
