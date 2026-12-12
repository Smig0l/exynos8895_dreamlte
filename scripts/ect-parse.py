#!/usr/bin/env python3
"""Parse the Exynos8895 ECT (Exynos Characteristic Table) from an S-Boot image.

The ECT ships inside S-Boot on the boot LUN (/dev/sdb on the phone, "PARA003j"
at byte 285696 on the tested S8). Copy the LUN: ssh root@phone 'cat /dev/sdb' > sdb.bin
  ect-parse.py sdb.bin [dvfs_mif dvfs_int ...]   DVFS levels + MINLOCK tables
Layout from vendor drivers/soc/samsung/ect_parser.c. See HANDOFF-CPU.md §12.3.
"""
import struct,sys
d=open(sys.argv[1],'rb').read(); d=d[d.index(b'PARA0'):]; d=d[:struct.unpack_from('<I',d,8)[0]]
u=lambda o: struct.unpack_from('<I',d,o)[0]
def s(o):
    n=u(o)+1; name=d[o+4:o+4+n-1].decode(errors='replace')
    o+=4+n+((4-n%4)%4); return name,o
print('ECT',d[4:8],'size',u(8),'blocks',u(12))
o=16; blocks={}
for i in range(u(12)):
    n,o=s(o); off=u(o); o+=4; blocks[n]=off; print(' block',n,hex(off))
def hdr(b):
    o=blocks[b]; pv,ver,nd=u(o),u(o+4),u(o+8); p=o+12; doms=[]
    for i in range(nd):
        n,p=s(p); doms.append((n,blocks[b]+u(p))); p+=4
    return pv,doms
pv,doms=hdr('DVFS'); print('DVFS parser',pv,[n for n,_ in doms])
want=sys.argv[2:] or ['dvfs_mif','dvfs_int']
for n,o in doms:
    if n not in want: continue
    mx,mn=u(o),u(o+4); p=o+8
    if pv>=2: boot,res=u(p),u(p+4); p+=8
    mode=u(p) if pv>=3 else 1; p+= 4 if pv>=3 else 0
    nc,nl=u(p),u(p+4); p+=8; clks=[]
    for i in range(nc):
        if mode==2: clks.append(hex(u(p))); p+=4
        else: c,p=s(p); clks.append(c)
    lv=[(u(p+8*i),u(p+8*i+4)) for i in range(nl)]; p+=8*nl
    print(f'\n{n}: max {mx} min {mn} boot_idx {boot} resume_idx {res} mode {mode} clocks {nc}')
    print('  clocks:',clks)
    for i,(f,en) in enumerate(lv):
        print(f'  L{i:2} {f:8} en={en}', [u(p+4*(i*nc+k)) for k in range(nc)])
if 'MINLOCK' in blocks:
    pv,doms=hdr('MINLOCK'); print('\nMINLOCK', [n for n,_ in doms])
    for n,o in doms:
        k=u(o); print(n, [(u(o+4+8*i),u(o+8+8*i)) for i in range(k)])
