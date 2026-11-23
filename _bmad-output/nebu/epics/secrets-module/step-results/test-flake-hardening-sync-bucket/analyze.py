import sys, bisect, collections
P=sys.argv[1]
ev=[l.split(' ',4) for l in open(P).read().splitlines() if l.startswith('E ')]
calls=[(int(l.split()[1]),l.split()[2]) for l in open(P+'.c') if l.startswith('C ')]
bs=[(int(l.split()[1]),float(l.split()[3])) for l in open(P+'.b') if l.startswith('B ')]
bt=[t for t,_ in bs]
def bucket_at(t):
    i=bisect.bisect_right(bt,t)-1
    if i<0 or t-bs[i][0]>300: return 100.0  # no fresh sample = row absent = full bucket
    return bs[i][1]
ms=[(int(e[1]),e[3]) for e in ev if e[2]=='module_started']
me={e[3]:int(e[1]) for e in ev if e[2]=='module_finished'}
ms_map={m:t for t,m in ms}
# SyncConcurrent
t0=ms_map.get('Nebu.Web.SyncConcurrentTest'); 
print('SyncConcurrentTest start bucket:', bucket_at(t0), 'samples before:', [ (t0-t, b) for t,b in bs if t0-3000<=t<=t0][-8:])
# modules ordered; those immediately preceding
order=sorted(ms)
idx=[m for _,m in order].index('Nebu.Web.SyncConcurrentTest')
print('preceding modules:')
for t,m in order[max(0,idx-6):idx+1]:
    n=[c for c in calls if t<=c[0]<=me.get(m,t)]
    print(' ',m,'start',t-order[0][0],'dur',me.get(m,t)-t,dict(collections.Counter(c[1] for c in n)))
# sync-phase = after last async module finish? find min bucket at each sync module start
starts=[(m,bucket_at(t)) for t,m in order]
vals=[b for _,b in starts if b is not None]
print('modules',len(starts),'start bucket <88:',sum(1 for v in vals if v<88),'<50:',sum(1 for v in vals if v<50),'<=10:',sum(1 for v in vals if v<=10))
# per-module sync/login calls (attribute by module window; async overlap -> approx)
agg=collections.defaultdict(collections.Counter)
for t,m in order:
    e=me.get(m,t)
    for c in calls:
        pass
# faster: sort calls
ct=[c[0] for c in calls]
for t,m in order:
    e=me.get(m,t)
    lo=bisect.bisect_left(ct,t);hi=bisect.bisect_right(ct,e)
    for c in calls[lo:hi]: agg[m][c[1]]+=1
top=sorted(agg.items(), key=lambda kv:-kv[1].get('sync',0))[:15]
print('top /sync callers (window attribution):')
for m,c in top: print(' ',m,dict(c))
print('top login callers:')
for m,c in sorted(agg.items(), key=lambda kv:-kv[1].get('login',0))[:8]: print(' ',m,dict(c))
print('tiers total:',dict(collections.Counter(c[1] for c in calls)))
