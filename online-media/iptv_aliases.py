"""Local, ambiguity-safe channel display aliases. Never changes channel identity."""
from functools import lru_cache
import json,re,sys,unicodedata
from pathlib import Path

TABLE=Path(__file__).with_name('iptv_aliases.txt')
def normalize(value):
    return unicodedata.normalize('NFKC',str(value or '')).strip().casefold()

@lru_cache(maxsize=1)
def catalog():
    exact={};primary={};patterns=[];keywords={}
    try:raw=TABLE.read_text('utf-8-sig')
    except OSError:raw=''
    for line in raw.splitlines():
        line=line.strip()
        if not line or line.startswith('#'):continue
        fields=[v.strip()for v in line.split(',')];name=fields[0]
        if not name:continue
        primary.setdefault(normalize(name),set()).add(name)
        words=[]
        for alias in fields:
            if alias.startswith('re:'):
                pattern=alias[3:]
                # The supplied table quotes backslashes once (\\s -> \s).
                pattern=pattern.replace('\\\\','\\')
                if len(pattern)<=512:
                    try:patterns.append((name,re.compile(pattern,re.I)))
                    except re.error:pass
            elif alias:
                exact.setdefault(normalize(alias),set()).add(name);words.append(alias)
        keywords.setdefault(name,[]).extend(words)
    return primary,exact,patterns,{k:'\n'.join(dict.fromkeys(v))for k,v in keywords.items()}

@lru_cache(maxsize=20000)
def canonical(value):
    if not isinstance(value,str)or len(value)>256:return None
    primary,exact,patterns,_=catalog();key=normalize(value)
    hits=primary.get(key)or exact.get(key)
    if not hits:hits={name for name,pattern in patterns if pattern.search(unicodedata.normalize('NFKC',value))}
    target=next(iter(hits))if len(hits)==1 else None
    quality=re.search(r'(?<![0-9])([48]k)',key)
    # A broad station regex must not erase a distinct UHD channel identity.
    if target and quality and quality[1]not in normalize(target):return None
    return target

def metadata(name):
    target=canonical(name)
    if not target:return {'alias_version':1}
    return {'canonical_name':target,'alias_search':catalog()[3][target],'alias_version':1}

def enrich(channels):
    for channel in channels:channel.update(metadata(channel.get('name')))
    return channels

def main():
    # Names only; no URLs, credentials, network or arbitrary commands.
    path=Path(sys.argv[2])if len(sys.argv)==3 and sys.argv[1]=='--request-file'else None
    if path is None:raise ValueError('request')
    with path.open('rb')as stream:raw=stream.read(2*1024*1024+1)
    if len(raw)>2*1024*1024:raise ValueError('size')
    names=json.loads(raw)
    if not isinstance(names,list)or len(names)>10000 or any(not isinstance(n,str)or len(n)>512 for n in names):raise ValueError('names')
    result={name:metadata(name)for name in dict.fromkeys(names)}
    sys.stdout.buffer.write(json.dumps(result,ensure_ascii=False,separators=(',',':')).encode('utf-8'))
if __name__=='__main__':main()
