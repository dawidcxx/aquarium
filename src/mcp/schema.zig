//! JSON schemas advertised through tools/list.
pub const spawn =
    \\{"type":"object","properties":{"argv":{"type":"array","items":{"type":"string"},"minItems":1},"cwd":{"type":"string","pattern":"^/"},"env":{"type":"object","additionalProperties":{"type":"string"},"description":"Per-client overrides. Display, runtime and session bus variables are reserved."},"backend":{"enum":["wayland","xwayland"],"default":"wayland"}},"required":["argv"],"additionalProperties":false}
;
pub const tail =
    \\{"type":"object","properties":{"launch_id":{"type":"integer","minimum":1},"stream":{"enum":["stdout","stderr"],"default":"stderr"},"max_bytes":{"type":"integer","minimum":1,"maximum":16384,"default":4096}},"required":["launch_id"],"additionalProperties":false}
;
const object = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{";
const end = "}}";
const required = "},\"required\":";
const nonempty = "{\"type\":\"string\",\"minLength\":1}";
const focus = ",\"if_focused\":" ++ nonempty;
const axis = "{\"type\":\"number\",\"minimum\":0,\"maximum\":1}";
const xy = "\"x\":" ++ axis ++ ",\"y\":" ++ axis;
const point = object ++ xy ++ required ++ "[\"x\",\"y\"]}";
const button = ",\"button\":{\"enum\":[\"left\",\"middle\",\"right\"],\"default\":\"left\"}";
const step = "{\"type\":\"integer\",\"minimum\":-1000,\"maximum\":1000,\"default\":0}";
const natural = "{\"type\":\"integer\",\"minimum\":0}";
const extent = "{\"type\":\"integer\",\"minimum\":1}";
const rect = object ++ "\"x\":" ++ natural ++ ",\"y\":" ++ natural ++ ",\"width\":" ++ extent ++ ",\"height\":" ++ extent ++
    required ++ "[\"x\",\"y\",\"width\",\"height\"]}";
const region_field = "\"region\":" ++ rect;
const text_field = "\"text\":" ++ nonempty;
const search_fields = ",\"match\":{\"enum\":[\"contains\",\"exact\"],\"default\":\"contains\"},\"case_sensitive\":{\"type\":\"boolean\",\"default\":false}," ++ region_field;

pub const window_action = object ++ "\"id\":" ++ nonempty ++ required ++ "[\"id\"]}";
pub const click = object ++ xy ++ button ++ ",\"count\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":3,\"default\":1}" ++ focus ++ required ++ "[\"x\",\"y\"]}";
pub const scroll = object ++ xy ++ ",\"dx\":" ++ step ++ ",\"dy\":" ++ step ++ focus ++ required ++ "[\"x\",\"y\"],\"anyOf\":[{\"required\":[\"dx\"]},{\"required\":[\"dy\"]}]}";
pub const drag = object ++ "\"from\":" ++ point ++ ",\"to\":" ++ point ++ button ++ focus ++ required ++ "[\"from\",\"to\"]}";
pub const key = object ++ "\"key\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":63}" ++
    ",\"modifiers\":{\"type\":\"array\",\"uniqueItems\":true,\"items\":{\"enum\":[\"ctrl\",\"alt\",\"shift\",\"super\"]},\"default\":[]}" ++ focus ++ required ++ "[\"key\"]}";
pub const text = object ++ "\"text\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":16384}" ++ focus ++ required ++ "[\"text\"]}";
pub const region = object ++ region_field ++ end;
pub const find = object ++ text_field ++ search_fields ++ required ++ "[\"text\"]}";
pub const clipboard = object ++ "\"text\":{\"type\":\"string\"}" ++ required ++ "[\"text\"]}";
pub const paste = object ++ text_field ++ focus ++ required ++ "[\"text\"]}";
pub const tree = object ++ "\"root\":" ++ nonempty ++ ",\"max_nodes\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":1024,\"default\":256}" ++ end;
pub const action = object ++ "\"id\":" ++ nonempty ++ ",\"action\":" ++ nonempty ++ required ++ "[\"id\",\"action\"]}";
pub const wait = object ++ text_field ++ search_fields ++
    ",\"timeout_ms\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":30000,\"default\":5000}" ++
    ",\"window\":" ++ object ++ "\"id\":" ++ nonempty ++ ",\"app_id\":" ++ nonempty ++ ",\"title_contains\":" ++ nonempty ++ "},\"minProperties\":1}" ++
    ",\"focused\":" ++ nonempty ++ ",\"closed\":" ++ nonempty ++
    "},\"oneOf\":[{\"required\":[\"window\"]},{\"required\":[\"focused\"]},{\"required\":[\"closed\"]},{\"required\":[\"text\"]}]," ++
    "\"dependentRequired\":{\"match\":[\"text\"],\"case_sensitive\":[\"text\"],\"region\":[\"text\"]}}";
