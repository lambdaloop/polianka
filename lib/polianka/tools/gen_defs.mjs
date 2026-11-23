// OPTIONAL importer. defs.json is the source of truth and is edited in place; this script is only for
// a one-off re-import from a TS tool table checkout (nothing in the build or tests reads the TS repo):
//   node lib/polianka/tools/gen_defs.mjs "$(realpath <ts-checkout>/ext/src)" > lib/polianka/tools/defs.json
// (absolute path: the import resolves relative to this file). Elixir-only tools (hub_run_approved, the
// Elixir broker) are not in the TS table: they live in elixir_only.json next to this file and are merged in.
// A minimal TypeBox stand-in turns Type.* calls into plain JSON Schema.

const opt=Symbol('opt');
const w=(s,o)=>Object.assign(s,o||{});
const Type={
 String:o=>w({type:'string'},o), Number:o=>w({type:'number'},o), Boolean:o=>w({type:'boolean'},o), Integer:o=>w({type:'integer'},o),
 Null:()=>({type:'null'}), Any:o=>w({},o), Unknown:o=>w({},o),
 Literal:(v,o)=>w({const:v},o),
 Optional:s=>{s[opt]=true;return s},
 Array:(i,o)=>w({type:'array',items:i},o),
 Union:(a,o)=>w({anyOf:a},o),
 Record:(k,v,o)=>w({type:'object',additionalProperties:v},o),
 Object:(p,o)=>{const req=Object.keys(p).filter(k=>!p[k][opt]);return w({type:'object',properties:p,required:req},o)},
};
const m=await import(process.argv[2]+'/tools.ts');
const defs=[...m.toolDefs(Type)];
const names=[...m.POLIANKA_TOOL_NAMES];
const roles=Object.fromEntries(Object.entries(m.ROLE_TOOLS).map(([r,l])=>[r,[...l]]));
const {readFileSync}=await import('node:fs');
const extra=JSON.parse(readFileSync(new URL('./elixir_only.json',import.meta.url),'utf8')).tools;
const ins=(list,item,after,key=x=>x)=>{
 if(list.some(x=>key(x)===key(item)))return;
 const i=list.findIndex(x=>key(x)===after);
 i<0?list.push(item):list.splice(i+1,0,item);
};
for(const t of extra){
 const n=t.def.name;
 ins(names,n,t.after);
 ins(defs,t.def,t.after,x=>x.name);
 for(const [r,a] of Object.entries(t.roles))if(roles[r])ins(roles[r],n,a);
}
console.log(JSON.stringify({names,roles,defs},null,1));
