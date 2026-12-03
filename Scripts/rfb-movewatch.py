import socket, struct, time, sys
s=socket.create_connection(("127.0.0.1",5913),timeout=10)
def rx(n):
    b=b""
    while len(b)<n:
        c=s.recv(n-len(b))
        if not c: raise EOFError
        b+=c
    return b
rx(12); s.sendall(b"RFB 003.008\n"); n=rx(1)[0]; rx(n); s.sendall(b"\x01"); rx(4); s.sendall(b"\x01")
h=rx(24); W,H=struct.unpack(">HH",h[:4]); rx(struct.unpack(">I",h[20:24])[0])
s.sendall(struct.pack(">BBHi",2,0,1,0)); s.sendall(struct.pack(">BBHHHH",3,0,0,0,W,H))
s.settimeout(0.05); t0=time.time(); last=t0; ups=0; nextmove=t0; x=0
while time.time()-t0<12:
    if time.time()>=nextmove:
        x=(x+37)%400; s.sendall(struct.pack(">BBHH",5,0,200+x,300+x//2)); nextmove+=0.2
    try: t=rx(1)[0]
    except socket.timeout: t=None
    if t==0:
        rx(1); nr=struct.unpack(">H",rx(2))[0]
        for _ in range(nr):
            _,_,w,hh,enc=struct.unpack(">HHHHi",rx(12)); rx(w*hh*4)
        ups+=1; s.sendall(struct.pack(">BBHHHH",3,1,0,0,W,H))
    if time.time()-last>=1:
        print(f"t={time.time()-t0:4.1f}s updates={ups}",flush=True); last=time.time(); ups=0
