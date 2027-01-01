// Talks to the passwords service over its private socket.
import { request } from "node:http"

export function passwordsService(socketPath) {
  return (action, input = {}, timeout = 120_000) =>
    new Promise((resolve, reject) => {
      const call = request({ socketPath, path: `/${action}`, method: "POST", timeout }, (response) => {
        let body = ""
        response.setEncoding("utf8").on("data", (text) => (body += text))
        response.on("error", reject)
        response.on("end", () => {
          try {
            resolve(JSON.parse(body))
          } catch (error) {
            reject(error)
          }
        })
      })
      call.on("error", reject)
      call.on("timeout", () => call.destroy(new Error("The passwords service didn't answer.")))
      call.end(JSON.stringify(input))
    })
}
