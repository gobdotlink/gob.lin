/// The lines that the app reads. Each names itself in `event`. A `Passage` is one too.
struct Loading: Encodable {
    let event = "loading"
}

struct Ready: Encodable {
    let event = "ready"
    let neural_layers = 0
    let note = "this model runs on the GPU"
}

struct Progress: Encodable {
    let event = "progress"
    let seconds: Double
    let neural_layers = 0
}

struct Done: Encodable {
    let event = "done"
    let seconds: Double
    let missing: Double
}

struct Prepared: Encodable {
    let event = "prepared"
    /// None that anyone could choose, but the app keeps what it gets here and gives it back.
    let settings = "{}"
    let gpu_speed: Double
}

struct Problem: Encodable {
    let event = "error"
    let code: String
    let message: String
}
