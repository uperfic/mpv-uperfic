"""Bounded XMLTV index worker. No playback, config writes or automatic network.

Requests arrive in a short-lived private envelope (Windows mpv cannot pipe stdin).
Never put signed subscription URLs in process args.
Refresh produces an immutable index; the Lua owner validates its lease before
publishing a small pointer. Queries open that index read-only and return a page.
"""
from __future__ import annotations
import codecs
import datetime as dt
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import sqlite3
import ssl
import sys
import time
import unicodedata
from urllib.parse import urljoin, urlsplit, quote
from urllib.request import Request, build_opener, HTTPSHandler, HTTPRedirectHandler, ProxyHandler
from urllib.error import HTTPError, URLError
import uuid
from xml.parsers import expat
import certifi

sys.path.insert(0,str(Path(__file__).resolve().parent))

WIRE_LIMIT=32*1024*1024
XML_LIMIT=128*1024*1024
DB_LIMIT=96*1024*1024
CACHE_LIMIT=512*1024*1024
PROGRAM_LIMIT=1_000_000
CHANNEL_LIMIT=50_000
TEXT_LIMIT=65_536
DEPTH_LIMIT=32
PAGE_LIMIT=80
SCHEMA=1
SAFE_FILE=re.compile(r'epg-[a-f0-9]{32}\.sqlite\Z')

class EpgError(Exception):
    pass

def fail(code):
    raise EpgError(code)

def normalize(value):
    # Preserve region, numbers, punctuation and HD/4K/8K. No fuzzy auto-match.
    return ' '.join(unicodedata.normalize('NFKC',str(value)).split()).casefold()

def text(value,limit=TEXT_LIMIT):
    return ' '.join(str(value or '').replace('\x00','').split())[:limit]

def timestamp(value):
    m=re.fullmatch(r'(\d{14})\s+([+-])(\d{2})(\d{2})',value or '')
    if not m: return None
    if int(m[3])>14 or int(m[4])>59 or int(m[3])==14 and int(m[4]):return None
    try:
        offset=(int(m[3])*60+int(m[4]))*(1 if m[2]=='+' else -1)
        return int(dt.datetime.strptime(m[1],'%Y%m%d%H%M%S').replace(tzinfo=dt.timezone(dt.timedelta(minutes=offset))).timestamp())
    except (ValueError,OverflowError):return None

def identity(c):
    ident=str(c.get('tvg_id') or '')
    name=ident or str(c.get('name') or '')
    group=str(c.get('group') or '')
    # Lua # counts UTF-8 bytes, not Unicode code points.
    return ('id:' if ident else 'name:')+str(len(name.encode('utf-8')))+':'+name+str(len(group.encode('utf-8')))+':'+group

def deadline_check(deadline):
    if time.monotonic()>deadline:fail('deadline')

def http_url(value):
    try:
        u=urlsplit(value)
        return u.scheme.lower() in ('http','https') and bool(u.hostname) and not u.username and not u.password and not re.search(r'[\x00-\x20\x7f]',value)
    except ValueError:return False

def download(location,output,old,deadline):
    """Existing certifi trust/env proxy policy; preserve signed query bytes."""
    if not http_url(location):fail('invalid_url')
    headers={'User-Agent':'libmpv','Accept':'application/xml,text/xml,application/gzip,*/*','Accept-Encoding':'identity'}
    if old.get('etag'):headers['If-None-Match']=old['etag']
    if old.get('last_modified'):headers['If-Modified-Since']=old['last_modified']
    current=location
    class NoRedirect(HTTPRedirectHandler):
        def redirect_request(self,*args,**kwargs):return None
    opener=build_opener(ProxyHandler(),HTTPSHandler(context=ssl.create_default_context(cafile=certifi.where())),NoRedirect())
    for hop in range(6):
            deadline_check(deadline)
            try:
                parsed=urlsplit(current)
                # urllib leaves existing %-escapes untouched, including case.
                safe="/%:@!$&'()*+,;=-._~?[]"
                target=parsed._replace(netloc=parsed.netloc.encode('idna').decode('ascii'),path=quote(parsed.path,safe=safe),query=quote(parsed.query,safe=safe),fragment='').geturl()
                try:response=opener.open(Request(target,headers=headers),timeout=10)
                except HTTPError as error:response=error
            except TimeoutError:fail('timeout')
            except URLError as error:fail('timeout' if isinstance(error.reason,TimeoutError) else 'network')
            with response:
                if response.status in (301,302,303,307,308):
                    target=urljoin(current,response.headers.get('Location',''))
                    if hop==5 or not http_url(target) or urlsplit(current).scheme=='https' and urlsplit(target).scheme!='https':fail('redirect')
                    if (urlsplit(current).scheme,urlsplit(current).netloc)!=(urlsplit(target).scheme,urlsplit(target).netloc):
                        headers.pop('If-None-Match',None);headers.pop('If-Modified-Since',None)
                    current=target;continue
                if response.status==304:return {'not_modified':True}
                if response.status!=200:fail('http_'+str(response.status))
                length=response.headers.get('Content-Length','')
                if length.isdigit() and int(length)>WIRE_LIMIT:fail('download_limit')
                size=0;started=time.monotonic()
                with output.open('wb') as stream:
                    # raw read leaves content compression to our own bounded gzip layer.
                    while block:=response.read(32768):
                        deadline_check(deadline);size+=len(block)
                        if size>WIRE_LIMIT:fail('download_limit')
                        stream.write(block)
                        # Limit EPG transfer to ~1 MiB/s without occupying player thread.
                        delay=size/(1024*1024)-(time.monotonic()-started)
                        if delay>0:time.sleep(min(delay,.05))
                return {'etag':text(response.headers.get('ETag'),512),'last_modified':text(response.headers.get('Last-Modified'),512),'wire_bytes':size}
    fail('redirect')

def xml_chunks(path,deadline):
    """Detect gzip by content, bound expansion, strict declaration/BOM decoding."""
    with Path(path).open('rb') as raw:
        magic=raw.read(4);raw.seek(0)
        stream=gzip.GzipFile(fileobj=raw) if magic.startswith(b'\x1f\x8b') else raw
        try:
            prefix=stream.read(4096)
            if prefix.startswith((b'\xff\xfe',b'\xfe\xff')):encoding='utf-16'
            elif prefix.startswith(b'\xef\xbb\xbf'):encoding='utf-8-sig'
            elif prefix.startswith(b'<\0'):encoding='utf-16-le'
            elif prefix.startswith(b'\0<'):encoding='utf-16-be'
            else:
                m=re.search(br'^\s*<\?xml[^>]*encoding\s*=\s*[\'\"]([^\'\"]+)',prefix,re.I)
                encoding=m[1].decode('ascii').lower() if m else 'utf-8'
            canonical=codecs.lookup(encoding).name
            if canonical not in {'utf-8','utf-8-sig','utf-16','utf-16-le','utf-16-be','ascii','iso8859-1','gb18030','gbk','gb2312','big5'}:fail('encoding')
            decoder=codecs.getincrementaldecoder(encoding)(errors='strict');size=0
            block=prefix
            while block:
                deadline_check(deadline);size+=len(block)
                if size>XML_LIMIT:fail('xml_limit')
                yield decoder.decode(block)
                block=stream.read(32768)
            yield decoder.decode(b'',final=True)
        except (UnicodeError,LookupError):fail('encoding')
        except (gzip.BadGzipFile,EOFError):fail('gzip')
        finally:
            if stream is not raw:stream.close()

def create_db(path):
    con=sqlite3.connect(path)
    con.execute('PRAGMA page_size=4096')
    con.execute('PRAGMA max_page_count='+str(DB_LIMIT//4096))
    con.execute('PRAGMA cache_size=-4096')
    con.executescript('''PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL;
      CREATE TABLE channel(id TEXT PRIMARY KEY,names TEXT NOT NULL,conflict INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE name(value TEXT NOT NULL,channel TEXT NOT NULL);
      CREATE INDEX name_value ON name(value);
      CREATE TABLE programme(channel TEXT NOT NULL,start INTEGER NOT NULL,stop INTEGER,
        title TEXT NOT NULL,subtitle TEXT NOT NULL,description TEXT NOT NULL,category TEXT NOT NULL,icon TEXT NOT NULL,search TEXT NOT NULL,catchup_id TEXT NOT NULL);
      CREATE UNIQUE INDEX programme_unique ON programme(channel,start,COALESCE(stop,-1),title);
      CREATE INDEX programme_time ON programme(channel,start,stop);
      CREATE INDEX programme_start ON programme(start);
      CREATE TABLE meta(key TEXT PRIMARY KEY,value TEXT NOT NULL);
    ''')
    return con

def parse_xml(path,con,deadline):
    stats={k:0 for k in ('channels','programmes','invalid','missing_stop','duplicate','duplicate_channel','unknown_channel','overlap','missing_timezone')}
    parser=expat.ParserCreate(namespace_separator='|');stack=[];record=None;field=None;buffer=[];field_size=0;root_seen=False
    batch=[]
    def reject(*a):fail('xml_entity')
    def doctype(name,sysid,pubid,internal):
        if internal or name!='tv':fail('xml_entity')
    parser.StartDoctypeDeclHandler=doctype
    parser.EntityDeclHandler=reject;parser.ExternalEntityRefHandler=reject
    parser.SetParamEntityParsing(expat.XML_PARAM_ENTITY_PARSING_NEVER)
    def flush():
        if batch:
            before=con.total_changes
            con.executemany('INSERT OR IGNORE INTO programme VALUES(?,?,?,?,?,?,?,?,?,?)',batch)
            stats['duplicate']+=len(batch)-(con.total_changes-before);batch.clear()
    def start(name,attrs):
        nonlocal record,field,buffer,field_size,root_seen
        stack.append(name)
        if len(stack)>DEPTH_LIMIT or sum(len(k)+len(v) for k,v in attrs.items())>TEXT_LIMIT:fail('xml_structure_limit')
        if '|include' in name or '|fallback' in name:fail('xml_include')
        if len(stack)==1:
            if name!='tv':fail('not_xmltv')
            root_seen=True
        if len(stack)==2 and name in ('channel','programme'):
            record={'kind':name,'attrs':attrs,'fields':{},'text_size':0}
        if record and len(stack)==3:
            if name in ('display-name','title','sub-title','desc','category'):
                field=name;buffer=[];field_size=0;record['lang']=text(attrs.get('lang'),32)
            elif name=='icon':record['icon']=text(attrs.get('src'),2048)
    def chars(data):
        nonlocal field_size
        if record:
            record['text_size']+=len(data)
            if record['text_size']>TEXT_LIMIT:fail('xml_text_limit')
        if field:
            field_size+=len(data)
            if field_size>TEXT_LIMIT:fail('xml_text_limit')
            buffer.append(data)
    def end(name):
        nonlocal record,field
        if record and len(stack)==3 and field==name:
            value=text(''.join(buffer));values=record['fields'].setdefault(name,[])
            if value:values.append({'lang':record['lang'],'text':value})
            field=None
        if record and len(stack)==2:
            a=record['attrs'];f=record['fields']
            if record['kind']=='channel':
                ident=text(a.get('id'),512);names=f.get('display-name',[])
                if not ident or not names:stats['invalid']+=1
                elif con.execute('SELECT 1 FROM channel WHERE id=?',(ident,)).fetchone():
                    con.execute('UPDATE channel SET conflict=1 WHERE id=?',(ident,));stats['duplicate_channel']+=1
                else:
                    con.execute('INSERT INTO channel(id,names) VALUES(?,?)',(ident,json.dumps(names,ensure_ascii=False)))
                    con.executemany('INSERT INTO name VALUES(?,?)',[(normalize(x['text']),ident) for x in names]);stats['channels']+=1
                    if stats['channels']>CHANNEL_LIMIT:fail('channel_limit')
            else:
                start_at=timestamp(a.get('start'));stop_at=timestamp(a.get('stop')) if 'stop' in a else None
                ident=text(a.get('channel'),512);titles=f.get('title',[])
                stats['missing_timezone']+=bool(a.get('start') and not re.search(r' [+-]\d{4}$',a['start']))
                if start_at is None or not ident or not titles or ('stop' in a and (stop_at is None or stop_at<=start_at)):
                    stats['invalid']+=1
                else:
                    stats['missing_stop']+=stop_at is None
                    batch.append((ident,start_at,stop_at,*[json.dumps(f.get(k,[]),ensure_ascii=False) for k in ('title','sub-title','desc','category')],record.get('icon',''),normalize(' '.join(x['text'] for x in titles)),text(a.get('catchup-id'),16384)))
                    stats['programmes']+=1
                    if stats['programmes']>PROGRAM_LIMIT:fail('programme_limit')
                    if len(batch)>=512:flush();deadline_check(deadline)
            record=None;field=None
        stack.pop()
    parser.StartElementHandler=start;parser.EndElementHandler=end;parser.CharacterDataHandler=chars
    try:
        for chunk in xml_chunks(path,deadline):parser.Parse(chunk,False)
        parser.Parse('',True)
    except expat.ExpatError:fail('xml_malformed')
    if not root_seen:fail('not_xmltv')
    flush()
    stats['unknown_channel']=con.execute('SELECT count(*) FROM programme WHERE channel NOT IN(SELECT id FROM channel)').fetchone()[0]
    con.execute('DELETE FROM programme WHERE channel NOT IN(SELECT id FROM channel)')
    stats['programmes']=con.execute('SELECT count(*) FROM programme').fetchone()[0]
    # Track overlap, but retain all real entries. Ambiguous current queries return no selection.
    stats['overlap']=con.execute('''SELECT count(*) FROM (SELECT start,max(stop) OVER(PARTITION BY channel ORDER BY start,stop ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) prev FROM programme) WHERE start<prev''').fetchone()[0]
    if not stats['channels']:fail('no_channels')
    for key,value in {'schema':SCHEMA,'stats':stats,'updated':int(time.time())}.items():con.execute('INSERT INTO meta VALUES(?,?)',(key,json.dumps(value)))
    con.commit()
    if con.execute('PRAGMA quick_check').fetchone()[0]!='ok':fail('index_invalid')
    return stats

def cache_path(root,filename):
    if not isinstance(filename,str) or not SAFE_FILE.fullmatch(filename):fail('cache_name')
    root=Path(root).resolve();path=(root/filename).resolve()
    if path.parent!=root:fail('cache_path')
    return path

def refresh(req):
    root=Path(req['cache_root']).resolve();root.mkdir(parents=True,exist_ok=True)
    collect(req)
    filename='epg-'+uuid.uuid4().hex+'.sqlite';db=cache_path(root,filename);temp=root/(filename+'.download')
    con=None;started=time.monotonic();deadline=started+90
    try:
        loc=req['location'];old=req.get('old') or {};headers={}
        if req.get('type')=='url':
            headers=download(loc,temp,old,deadline)
            if headers.get('not_modified'):
                # Never accept 304 without a valid previous readable index.
                with open_index({**req,'file':old.get('file')}) as cached:read_meta(cached)
                return {'ok':True,'not_modified':True,'checked':int(time.time())}
            source=temp
        else:
            source=Path(loc)
            if not source.is_absolute() or not source.is_file():fail('file_missing')
            if source.stat().st_size>WIRE_LIMIT:fail('download_limit')
        if sum(p.stat().st_size for p in root.glob('epg-*') if p.is_file())>CACHE_LIMIT-DB_LIMIT:fail('cache_limit')
        con=create_db(db);con.set_progress_handler(lambda:1 if time.monotonic()>deadline else 0,10000)
        stats=parse_xml(source,con,deadline);con.close();con=None
        if db.stat().st_size>DB_LIMIT:fail('index_limit')
        with db.open('r+b') as stream:os.fsync(stream.fileno())
        return {'ok':True,'file':filename,'stats':stats,'updated':int(time.time()),'bytes':db.stat().st_size,'elapsed_ms':round((time.monotonic()-started)*1000,2),**headers}
    except BaseException:
        if con:con.close()
        db.unlink(missing_ok=True);raise
    finally:temp.unlink(missing_ok=True)

def collect(req):
    """Only expired worker-owned files in this dedicated directory. No recursion.

    Ten-minute grace exceeds worker/query deadlines and other-window leases.
    All referenced snapshots, including disabled sources, remain protected.
    """
    # A failed configuration read must never become permission to remove caches.
    protected=req.get('keep')
    if not isinstance(protected,list) or any(not isinstance(v,str) or not re.fullmatch(r'epg-[a-f0-9]{32}\.sqlite',v) for v in protected):
        return {'ok':True,'removed':0,'bytes':0,'skipped':True}
    root=Path(req['cache_root']).resolve();keep=set(protected)
    removed=0;reclaimed=0
    if not root.is_dir():return {'ok':True,'removed':0,'bytes':0}
    for item in root.iterdir():
        if not re.fullmatch(r'epg-[a-f0-9]{32}\.sqlite(?:\.download|-journal)?',item.name):continue
        base=item.name[:43]
        if base in keep or item.is_symlink():continue
        try:
            stat=item.stat()
            if item.is_file() and time.time()-stat.st_mtime>600:
                # resolve before deletion; never follow a computed external target.
                if item.resolve().parent!=root:continue
                item.unlink();removed+=1;reclaimed+=stat.st_size
        except OSError:continue
    return {'ok':True,'removed':removed,'bytes':reclaimed}

def open_index(req):
    path=cache_path(req['cache_root'],req.get('file'))
    if not path.is_file() or path.stat().st_size>DB_LIMIT:fail('cache_missing')
    con=sqlite3.connect(path.as_uri()+'?mode=ro&immutable=1',uri=True);con.row_factory=sqlite3.Row
    con.execute('PRAGMA query_only=ON');deadline=time.monotonic()+5
    con.set_progress_handler(lambda:1 if time.monotonic()>deadline else 0,2000)
    return con

def read_meta(con):
    values={r[0]:json.loads(r[1]) for r in con.execute('SELECT key,value FROM meta')}
    if values.get('schema')!=SCHEMA:fail('cache_schema')
    return values

def choose(values,lang):
    values=json.loads(values) if isinstance(values,str) else values
    for value in values:
        if value.get('lang','').casefold().replace('_','-').split('-')[0]==lang.split('-')[0]:return value['text']
    return values[0]['text'] if values else ''

def station_alias(value):
    """Known CCTV channel names only; retain number, +, region and quality."""
    value=normalize(value);quality=''
    suffix=re.search(r'[\s_-]*(hd|4k|8k|高清)$',value)
    if suffix:quality='hd' if suffix[1] in ('hd','高清')else suffix[1];value=value[:suffix.start()]
    hit=re.fullmatch(r'cctv[\s_-]*(\d{1,2})(\+)?[\s_-]*(.*)',value)
    if not hit:return None
    number=str(int(hit[1]));key=number+('+' if hit[2]else '')
    names={'1':'综合','2':'财经','3':'综艺','4':'中文国际','5':'体育','5+':'体育赛事','6':'电影','7':'国防军事','8':'电视剧','9':'纪录','10':'科教','11':'戏曲','12':'社会与法','13':'新闻','14':'少儿','15':'音乐','16':'奥林匹克','17':'农业农村'}
    name=re.sub(r'[\s_-]+','',hit[3]);name=name[:-2]if name.endswith('频道')else name
    if key not in names or name not in ('',names[key]):return None
    return 'cctv:'+key+':'+quality

def match_channel(con,c,manual,aliases=None):
    key=identity(c)
    if key in manual:
        target=manual[key]
        if target is False:return {'state':'unbound','key':key}
        if isinstance(target,str) and con.execute('SELECT 1 FROM channel WHERE id=?',(target,)).fetchone():return {'state':'matched','key':key,'id':target,'via':'manual'}
        return {'state':'manual_missing','key':key}
    ident=str(c.get('tvg_id') or '')
    if ident:
        hit=con.execute('SELECT conflict FROM channel WHERE id=?',(ident,)).fetchone()
        if hit:return {'state':'conflict' if hit[0] else 'matched','key':key,'id':ident,'via':'id'}
        # An explicit unmatched ID does not silently fall back to a same-name channel.
        return {'state':'unmatched','key':key}
    for name in (c.get('tvg_name'),c.get('name')):
        if not name:continue
        hits=con.execute('SELECT DISTINCT n.channel,c.conflict FROM name n JOIN channel c ON c.id=n.channel WHERE n.value=? LIMIT 3',(normalize(name),)).fetchall()
        if len(hits)>1 or hits and hits[0][1]:return {'state':'conflict','key':key}
        if len(hits)==1:return {'state':'matched','key':key,'id':hits[0][0],'via':'name'}
    from iptv_aliases import canonical
    def table_alias(value):
        target=canonical(value)
        if not target:return None
        station=station_alias(value)
        # Keep the existing CCTV HD/SD disambiguation while adding the table.
        return target+'\x1f'+(station.rsplit(':',1)[-1]if station else '')
    for name in (c.get('tvg_name'),c.get('name')):
        alias=table_alias(name)
        if not alias:continue
        if aliases is None:aliases={}
        if 'table'not in aliases:
            catalog={}
            for row in con.execute('SELECT n.value,n.channel,c.conflict FROM name n JOIN channel c ON c.id=n.channel'):
                candidate=table_alias(row[0])
                if candidate:catalog.setdefault(candidate,{})[row[1]]=bool(row[2])
            aliases['table']=catalog
        hits=aliases['table'].get(alias,{})
        if len(hits)>1 or any(hits.values()):return {'state':'conflict','key':key}
        if len(hits)==1:return {'state':'matched','key':key,'id':next(iter(hits)),'via':'alias'}
    for name in (c.get('tvg_name'),c.get('name')):
        alias=station_alias(name)
        if not alias:continue
        if aliases is None:aliases={}
        if 'stations'not in aliases:
            catalog={}
            for row in con.execute("SELECT n.value,n.channel,c.conflict FROM name n JOIN channel c ON c.id=n.channel WHERE n.value LIKE 'cctv%'"):
                candidate=station_alias(row[0])
                if candidate:catalog.setdefault(candidate,{})[row[1]]=bool(row[2])
            aliases['stations']=catalog
        hits=aliases['stations'].get(alias,{})
        if len(hits)>1 or any(hits.values()):return {'state':'conflict','key':key}
        if len(hits)==1:return {'state':'matched','key':key,'id':next(iter(hits)),'via':'alias'}
    return {'state':'unmatched','key':key}

def programme(row,lang,now):
    result={k:row[k] for k in ('channel','start','stop')}
    result.update({k:choose(row[column],lang)[:maximum] for k,column,maximum in (('title','title',256),('subtitle','subtitle',512),('description','description',4096),('category','category',128))})
    result['state']='start_only' if row['stop'] is None else 'current' if row['start']<=now<row['stop'] else 'future' if row['start']>now else 'past'
    if 'rowid' in row.keys():result['rowid']=row['rowid']
    if 'catchup_id' in row.keys() and row['catchup_id']:result['catchup_id']=row['catchup_id']
    for entry in json.loads(row['title']):
        if entry.get('text','').startswith(result['title']) and entry.get('lang'):result['language']=entry['lang'];break
    if result['state']=='current':result['progress']=round((now-row['start'])/(row['stop']-row['start']),4)
    return result

def query(req):
    with open_index(req) as con:
        meta=read_meta(con);op=req.get('op');lang=req.get('language','zh').casefold();now=int(req.get('now',time.time()));manual=req.get('bindings') or {}
        result={'ok':True,'updated':meta['updated']};aliases={};limit=max(1,min(int(req.get('limit',40)),PAGE_LIMIT));offset=max(0,min(int(req.get('offset',0)),1_000_000))
        if op=='channels':
            keyword=normalize(req.get('query',''))[:128]
            rows=con.execute('SELECT id,names,conflict FROM channel WHERE id LIKE ? ESCAPE "!" OR id IN(SELECT channel FROM name WHERE value LIKE ? ESCAPE "!") ORDER BY id LIMIT ? OFFSET ?',('%'+keyword.replace('!','!!').replace('%','!%').replace('_','!_')+'%',)*2+(limit+1,offset)).fetchall()
            result.update(items=[{'id':r['id'],'name':choose(r['names'],lang),'conflict':bool(r['conflict'])} for r in rows[:limit]],more=len(rows)>limit)
        elif op in ('now','mapping'):
            channels=req.get('channels') or []
            if len(channels)>(10000 if op=='mapping' else PAGE_LIMIT):fail('query_limit')
            items={};counts={k:0 for k in ('total','id','name','alias','manual','unbound','unmatched','conflict','manual_missing')}
            for c in channels:
                m=match_channel(con,c,manual,aliases);key=m['key']
                if key in items:continue
                counts['total']+=1;counts[m.get('via') if m['state']=='matched' else m['state']]+=1
                if op=='now' and m['state']=='matched':
                    rows=con.execute('SELECT rowid,* FROM programme WHERE channel=? AND start<=? AND stop>? ORDER BY start DESC LIMIT 2',(m['id'],now,now)).fetchall()
                    if len(rows)>1:m['state']='overlap'
                    elif rows:m['current']=programme(rows[0],lang,now)
                    else:
                        span=con.execute('SELECT min(start),max(stop) FROM programme WHERE channel=?',(m['id'],)).fetchone()
                        m['state']='stale' if span[1] is not None and span[1]<=now else 'no_programme'
                    nxt=con.execute('SELECT rowid,* FROM programme WHERE channel=? AND start>? ORDER BY start LIMIT 1',(m['id'],now)).fetchone()
                    if nxt:m['next']=programme(nxt,lang,now)
                items[key]=m
            result.update(items=items,counts=counts,epg_channels=meta['stats']['channels'],programmes=meta['stats']['programmes'])
        elif op in ('days','schedule','search','detail'):
            c=req.get('channel') or {};m=match_channel(con,c,manual,aliases)
            if op!='search' and m['state']!='matched':return {**result,'match':m,'items':[]}
            if op=='days':
                days=con.execute('''WITH RECURSIVE spans(first,last) AS (
                  SELECT date(start,'unixepoch','localtime'),date(COALESCE(stop-1,start),'unixepoch','localtime')
                  FROM programme WHERE channel=?), days(day,last) AS (
                  SELECT first,last FROM spans UNION SELECT date(day,'+1 day'),last FROM days WHERE day<last)
                  SELECT DISTINCT day FROM days ORDER BY day LIMIT 367''',(m['id'],)).fetchall()
                return {**result,'match':m,'days':[r[0] for r in days if r[0]],'more':len(days)>366}
            if op=='schedule':
                # Local day boundaries constructed by caller; UTC timestamps in index.
                begin=int(req.get('begin',now));end=int(req.get('end',begin+86400))
                if end<=begin or end-begin>172800:fail('query_window')
                where='channel=? AND start<? AND (stop>? OR stop IS NULL AND start>=?)'
                params=(m['id'],end,begin,begin)
                if req.get('anchor') is not None:
                    anchor=int(req['anchor'])
                    target=con.execute('SELECT rowid,start FROM programme WHERE '+where+' AND (stop>? OR stop IS NULL AND start>=?) ORDER BY start,rowid LIMIT 1',params+(anchor,anchor)).fetchone()
                    if target:
                        before=con.execute('SELECT count(*) FROM programme WHERE '+where+' AND (start<? OR start=? AND rowid<?)',params+(target['start'],target['start'],target['rowid'])).fetchone()[0]
                        offset=before//limit*limit
                rows=con.execute('SELECT rowid,* FROM programme WHERE '+where+' ORDER BY start,rowid LIMIT ? OFFSET ?',params+(limit+1,offset)).fetchall()
                result['offset']=offset
                span=con.execute('SELECT min(start),max(COALESCE(stop,start)) FROM programme WHERE channel=?',(m['id'],)).fetchone()
                result.update(match=m,coverage=list(span))
            elif op=='detail':
                rows=con.execute('SELECT rowid,* FROM programme WHERE rowid=? AND channel=?',(int(req['rowid']),m['id'])).fetchall()
                result['match']=m
            else:
                keyword=text(req.get('query'),128)
                if len(keyword)<2:return {**result,'items':[],'more':False}
                keyword=normalize(keyword)
                live={};channels=req.get('channels')
                if channels is not None:
                    if len(channels)>10000:fail('query_limit')
                    for c in channels:
                        matched=match_channel(con,c,manual,aliases)
                        if matched['state']=='matched':live.setdefault(matched['id'],matched['key'])
                    if not live:return {**result,'items':[],'more':False}
                clause=' AND channel IN ('+','.join('?' for _ in live)+')' if channels is not None else ''
                timing=' AND start<=? AND stop>?' if req.get('current_only') is True else ''
                params=('%'+keyword.replace('!','!!').replace('%','!%').replace('_','!_')+'%',*live.keys())
                if timing:params+=(now,now)
                rows=con.execute('SELECT rowid,* FROM programme WHERE search LIKE ? ESCAPE "!"'+clause+timing+' ORDER BY CASE WHEN start<=? AND stop>? THEN 0 WHEN start>? THEN 1 ELSE 2 END,start,rowid LIMIT ? OFFSET ?',params+(now,now,now,limit+1,offset)).fetchall()
                result['live_keys']=live
            result.update(items=[{**programme(r,lang,now),'rowid':r['rowid']} for r in rows[:limit]],more=len(rows)>limit)
            if op=='schedule' and con.execute('SELECT count(*) FROM programme WHERE channel=? AND start<=? AND stop>?',(m['id'],now,now)).fetchone()[0]>1:
                result['overlap']=True
                for item in result['items']:
                    if item['state']=='current':item['state']='overlap';item.pop('progress',None)
        else:fail('operation')
        return result

def main():
    try:
        if len(sys.argv)==3 and sys.argv[1]=='--request-file':
            envelope=Path(sys.argv[2])
            if not envelope.is_absolute() or not re.fullmatch(r'epg-request-p\d+-t\d+-n\d+\.json',envelope.name):fail('request_file')
            try:
                with envelope.open('rb') as stream:raw=stream.read(4*1024*1024+1)
            finally:envelope.unlink(missing_ok=True)
        elif len(sys.argv)==1:raw=sys.stdin.buffer.read(4*1024*1024+1)
        else:fail('request_file')
        if len(raw)>4*1024*1024:fail('request_limit')
        req=json.loads(raw.decode('utf-8'));result=refresh(req) if req.get('op')=='refresh' else collect(req) if req.get('op')=='collect' else query(req)
    except EpgError as exc:result={'ok':False,'code':str(exc)}
    except (OSError,ValueError,sqlite3.Error,KeyError,TypeError):result={'ok':False,'code':'data_error'}
    except Exception:result={'ok':False,'code':'internal'}
    # Deliberately never emit raw exceptions, input URL, headers or XML fragments.
    sys.stdout.buffer.write(json.dumps(result,ensure_ascii=False,separators=(',',':')).encode('utf-8'))
    return 0 if result.get('ok') else 2

if __name__=='__main__':raise SystemExit(main())
