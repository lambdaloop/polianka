// Regenerates defs.json from the TS tool table (read only):
//   node lib/polianka/tools/gen_defs.mjs "$(realpath ../polianka/ext/src)" > lib/polianka/tools/defs.json
// (absolute path: the import resolves relative to this file). Keep hub_run_approved (Elixir broker).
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
const defs=m.toolDefs(Type);
console.log(JSON.stringify({names:m.POLIANKA_TOOL_NAMES,roles:m.ROLE_TOOLS,defs},null,1));
