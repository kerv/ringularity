import struct, sys
from capstone import *
BASE=0x10000000; APP_OFF=0x2400   # app.bin offset inside unpacked_flash_plain.bin
src=sys.argv[1]; dst=sys.argv[2]
plain=bytearray(open(src+'/unpacked_flash_plain.bin','rb').read())
app=open(src+'/app.bin','rb').read()
assert plain[APP_OFF:APP_OFF+len(app)]==app, 'app offset mapping wrong'
def off(a): return a-BASE+APP_OFF
R={'zero':0,'ra':1,'sp':2,'a0':10}
def I(op,f3,rd,rs1,imm): return ((imm&0xfff)<<20)|(R[rs1]<<15)|(f3<<12)|(R[rd]<<7)|op
def S_(f3,rs2,rs1,imm): return (((imm>>5)&0x7f)<<25)|(R[rs2]<<20)|(R[rs1]<<15)|(f3<<12)|((imm&0x1f)<<7)|0x23
def B(f3,rs1,rs2,imm):
    return (((imm>>12)&1)<<31)|(((imm>>5)&0x3f)<<25)|(R[rs2]<<20)|(R[rs1]<<15)|(f3<<12)|(((imm>>1)&0xf)<<8)|(((imm>>11)&1)<<7)|0x63
def J(rd,imm):
    assert -(1<<20)<=imm<(1<<20) and imm%2==0
    return (((imm>>20)&1)<<31)|(((imm>>1)&0x3ff)<<21)|(((imm>>11)&1)<<20)|(((imm>>12)&0xff)<<12)|(R[rd]<<7)|0x6f
def U(rd,imm20): return ((imm20&0xfffff)<<12)|(R[rd]<<7)|0x37
T=0x10023e40
GET_STATUS=0x100058a8; AUDIO_SW=0x100059fa; FEEDBACK=0x10017414
prog=[]
def at(i): return T+4*i
prog.append(I(0x13,0,'sp','sp',-16))               #0 addi sp,sp,-16
prog.append(S_(2,'ra','sp',12))                    #1 sw ra,12(sp)
prog.append(J('ra',GET_STATUS-at(2)))              #2 jal ra,get_status
prog.append(I(0x13,7,'a0','a0',0x10))              #3 andi a0,a0,0x10
prog.append(B(1,'a0','zero',at(8)-at(4)))          #4 bne a0,zero,stop
prog.append(I(0x13,0,'a0','zero',9))               #5 li a0,9
prog.append(J('ra',AUDIO_SW-at(6)))                #6 jal ra,audio_sw  (start)
prog.append(J('zero',at(10)-at(7)))                #7 j feedback
prog.append(I(0x13,0,'a0','zero',10))              #8 stop: li a0,10
prog.append(J('ra',AUDIO_SW-at(9)))                #9 jal ra,audio_sw  (stop)
prog.append(J('ra',FEEDBACK-at(10)))               #10 feedback: jal ra,0x10017414
prog.append(I(0x03,2,'ra','sp',12))                #11 lw ra,12(sp)
prog.append(I(0x13,0,'sp','sp',16))                #12 addi sp,sp,16
prog.append(U('a0',0x10038))                       #13 lui a0,0x10038
prog.append(I(0x67,0,'zero','ra',0))               #14 ret
code=b''.join(struct.pack('<I',w) for w in prog)
o=off(T); assert all(x==0 for x in plain[o-0x10:o+len(code)+0x10]), 'target not free'
plain[o:o+len(code)]=code
# hook: replace 'lui a0,0x10038' at 0x10017778 with jal ra,T
H=0x10017778; ho=off(H)
orig=bytes(plain[ho:ho+4])
md=Cs(CS_ARCH_RISCV,CS_MODE_RISCV32|CS_MODE_RISCVC)
oi=list(md.disasm(orig,H))[0]; assert (oi.mnemonic,oi.op_str)==('lui','a0, 0x10038'), (oi.mnemonic,oi.op_str)
plain[ho:ho+4]=struct.pack('<I',J('ra',T-H))
open(dst+'/unpacked_flash_plain.bin','wb').write(plain)
print('--- routine @',hex(T))
for x in md.disasm(bytes(plain[o:o+len(code)]),T): print(f'  {x.address:#x}: {x.mnemonic} {x.op_str}')
print('--- hook context')
for x in md.disasm(bytes(plain[ho-8:ho+12]),H-8): print(f'  {x.address:#x}: {x.mnemonic} {x.op_str}')
# version 132 -> 133 in the 0x25 device-info reply (addi a5,zero,0x84 @0x10006a58)
V=0x10006a58; vo=off(V)
vi=list(md.disasm(bytes(plain[vo:vo+4]),V))[0]; assert (vi.mnemonic,vi.op_str)==('addi','a5, zero, 0x84'),(vi.mnemonic,vi.op_str)
plain[vo:vo+4]=struct.pack('<I',I(0x13,0,'a0','zero',0) & 0 | ((0x85&0xfff)<<20)|(0<<15)|(0<<12)|(15<<7)|0x13)
print('version insn now:', [(x.mnemonic,x.op_str) for x in md.disasm(bytes(plain[vo:vo+4]),V)])
open(dst+'/unpacked_flash_plain.bin','wb').write(plain)
