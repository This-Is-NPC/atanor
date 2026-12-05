//! The exports the host calls besides `wasi:http`: the alarm, socket, local
//! socket, job (`@0.1.0` and `@0.2.0`), route-key (`@0.2.0`), and TCP
//! (`@0.2.0`) handlers. A component may export any subset of them.

pub mod alarm {
    wasmtime::component::bindgen!({
        path: ["../../wit/cell", "../../wit/config", "../../wit/worker", "wit"],
        world: "atanor:host/alarm-guest",
        exports: { default: async },
    });
}

pub mod socket {
    wasmtime::component::bindgen!({
        path: ["../../wit/cell", "../../wit/config", "../../wit/worker", "wit"],
        world: "atanor:host/socket-guest",
        exports: { default: async },
    });
}

pub mod job {
    wasmtime::component::bindgen!({
        path: ["../../wit/cell", "../../wit/config", "../../wit/worker", "wit"],
        world: "atanor:host/job-guest",
        exports: { default: async },
    });
}

pub mod local {
    wasmtime::component::bindgen!({
        path: ["../../wit/cell", "../../wit/config", "../../wit/worker", "wit"],
        world: "atanor:host/local-guest",
        exports: { default: async },
    });
}

pub mod job_v2 {
    wasmtime::component::bindgen!({
        path: ["../../wit/v0.2/cell", "../../wit/v0.2/worker", "wit-v2"],
        world: "atanor:host-v2/job-v2-guest",
        exports: { default: async },
    });
}

pub mod route_key {
    wasmtime::component::bindgen!({
        path: ["../../wit/v0.2/cell", "../../wit/v0.2/worker", "wit-v2"],
        world: "atanor:host-v2/route-key-guest",
        exports: { default: async },
    });
}

pub mod tcp {
    wasmtime::component::bindgen!({
        path: ["../../wit/v0.2/cell", "../../wit/v0.2/worker", "wit-v2"],
        world: "atanor:host-v2/tcp-guest",
        exports: { default: async },
    });
}
