const samples = [
  "Can you, can you move the review to Tuesday, actually Wednesday?",
  "Before we leave. One, pack the charger. Two, grab the tickets. Three, water the plants.",
  "Um, can you, can you fix the search results? Please keep the keyboard shortcuts and add a test for empty queries."
]
const field = document.querySelector('#spoken')
const result = document.querySelector('output')
const buttons = document.querySelectorAll('.choices button')
function render() {
  result.textContent = tidy(field.value)
}
buttons.forEach((button,i) => button.addEventListener('click', () => {
  buttons.forEach(b => b.setAttribute('aria-pressed',String(b===button)))
  field.value = samples[i]
  render()
}))
field.addEventListener('input', render)
render()
