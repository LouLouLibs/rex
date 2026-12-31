import pty,os,time,select,sys,shutil,fcntl,termios,struct
# usage: box.py TMPDIR NAME|all PROGRAM...   (a real terminal for each case; the program is the box)
T,ONLY,PROG=sys.argv[1],sys.argv[2],sys.argv[3:]
def gone(pid,t):
    e=time.time()+t
    while time.time()<e:
        if os.waitpid(pid,os.WNOHANG)[0]: return True
        time.sleep(.05)
    return False
def run(name,keys,reply="ok",want=None,cols=60,rows=9,draft=None,idea=""):
    if ONLY not in ("all",name): return
    d=f"{T}/say-{name}"; shutil.rmtree(d,ignore_errors=True)
    open(d+".about","w").write("An agent\nidle for 2m\nstatus\n"+idea+"\n"+(draft or ""))
    pid,fd=pty.fork()
    if pid==0:
        time.sleep(.2); os.execv(PROG[0],PROG+[d,d+".about"])
    fcntl.ioctl(fd,termios.TIOCSWINSZ,struct.pack("HHHH",rows,cols,0,0))
    out=b""; got=[]
    def rd(t):
        nonlocal out
        e=time.time()+t
        while time.time()<e:
            if select.select([fd],[],[],.03)[0]:
                try: out+=os.read(fd,65536)
                except OSError: return
            if os.path.exists(d+"/send"):
                os.rename(d+"/send",d+"/taken"); got.append(open(d+"/taken").read())
                if reply is not None: open(d+"/r","w").write(reply); os.rename(d+"/r",d+"/reply")
    e=time.time()+20
    while not os.path.exists(d+"/pid") and time.time()<e: rd(.1)
    rd(.5)
    for k in keys: os.write(fd,k); rd(.35)
    rd(1)
    done=gone(pid,3)
    if not done: os.kill(pid,15); rd(.5); done2=gone(pid,4)
    else: done2=True
    r=(got,done,not os.path.exists(d),done2)
    print("OK  " if (r==(want[0],want[1],True,True) or want[0] is None and len(got)==1 and r[1:]==(True,True,True)) else "FAIL",name,r, "" if (r==(want[0],want[1],True,True) or want[0] is None and len(got)==1 and r[1:]==(True,True,True)) else out[-300:])
P=lambda b:b"\x1b[200~"+b+b"\x1b[201~"
run("type",[b"hello \xc3\xa9",b"\r"],want=(["hello é"],True))
run("paste",[P(b"one\r\ntwo\tx\x1b[31m\x07"),b" end",b"\r"],want=(["one\ntwo    x[31m end"],True))
run("splitpaste",[b"\x1b[200~ab\rc",b"d\re\x1b[20",b"1~",b"\r"],want=(["ab\ncd\ne"],True))
run("newlines",[b"a",b"\x1b[13;2u",b"b",b"\n",b"c",b"\x1b\r",b"d",b"\x1b[106;5u",b"e",b"\x1b[13u"],want=(["a\nb\nc\nd\ne"],True))
run("edit",[b"one two three",b"\x17",b"\x1b[D"*4,b"X",b"\x01",b"Y",b"\x1b[C",b"\x1b[3~",b"\x05!",b"\x7f?",b"\r"],want=(["Yoe Xtwo ?"],True))
run("updown",[b"abcdef\n",b"gh\n",b"ijklmn",b"\x1b[A",b"1",b"\x1b[A",b"2",b"\x1b[B\x1b[B",b"3",b"\r"],want=(["abc2def\ngh1\nijk3lmn"],True))
run("refused",[b"keep me",b"\r"],reply="there is unsent text",want=(["keep me"],False))
run("retry",[b"keep",b"\r",b"!",b"\r"],reply="no",want=(["keep","keep!"],False))
run("empty",[b"  ",b"\r"],want=([],False))
run("esc1",[b"text",b"\x1b"],want=([],False))
run("esc2",[b"text",b"\x1b",b"\x1b"],want=([],True))
run("escempty",[b"\x1b"],want=([],True))
run("esckitty",[b"\x1b[27u"],want=([],True))
run("tiny",[b"word "*30,b"\x1b[A"*3,b"\r"],cols=12,rows=3,want=(["word "*30],True))

run("splitutf8",[b"a\xe2\x82",b"\xacb\xf0\x9f",b"\x99\x82",b"\r"],want=(["a€b🙂"],True))
run("splitkey",[b"ab\x1b[1;",b"5DX",b"\r"],want=(["Xab"],True))
run("draft",[b" more",b"\r"],draft="from a\nfile",want=(["from a\nfile more"],True))
run("draftesc",[b"\x1b"],draft="from a file",want=([],True))
run("wide",["日本語テキスト".encode()*6,b"\x1b[A",b"!",b"\r"],cols=30,want=(None,True))
run("click",[b"one two\nthree",b"\x1b[<0;8;4M\x1b[<0;8;4m",b"X",b"\x1b[<0;30;5M",b"Y",b"\x1b[<65;7;4M",b"Z",b"\x1b[<0;5;9M",b"!",b"\r"],want=(["one Xtwo\nthreeYZ!"],True))
run("words",[b"one two three",b"\x1bb",b"\x1b[1;5D",b"X",b"\x1bf",b"Y",b"\x15",b"Z",b"\x0b",b"\r"],want=(["Z"],True))
run("idea",[b"\t",b"!",b"\r"],idea="yes, go on",want=(["yes, go on!"],True))
run("ideakitty",[b"\x1b[9u",b"\x1b[13u"],idea="yes, go on",want=(["yes, go on"],True))
run("idearight",[b"\x1b[C",b"\r"],idea="yes, go on",want=(["yes, go on"],True))
run("ideaenter",[b"\r"],idea="yes, go on",want=([],False))
run("ideatyped",[b"no",b"\t",b"\r"],idea="yes, go on",want=(["no"],True))
run("ideaesc",[b"\x1b"],idea="yes, go on",want=([],True))
run("ideatakenesc",[b"\t",b"\x1b"],idea="yes, go on",want=([],True))
run("idealong",[b"\t",b"\r"],idea="word "*60+"end",want=(["word "*60+"end"],True))
