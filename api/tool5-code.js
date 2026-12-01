import { supabase, getUser, getCodeAccessUntil } from './_lib/common.js'

// Code dates are set in Central European Time
const CODE_TIME_ZONE = 'Europe/Berlin'

const CONTACT ='Too many attempts. Please contact sales@cx8motion.com.'

const MESSAGES = {
  expired: 'This code has expired.',
  full: 'This code has reached its limit.',
  used: "You've already used this code.",
  blocked: CONTACT,
}

// Free-access codes for Tool 5 (e.g. handed out at events).
// GET              → { until } end of the user's active free access, or null
// POST { code }    → { until } on success, otherwise an error message.
// Only wrong codes count as failed tries; after 3 the user is blocked.
export default async function handler(req, res) {
  const user = await getUser(req)
  if (!user) return res.status(401).json({ error: 'Login required' })

  if (req.method === 'GET') {
    return res.status(200).json({ until: await getCodeAccessUntil(user.id) })
  }
  if (req.method !== 'POST') return res.status(405).end()

  const code = req.body?.code
  if (typeof code !== 'string' || !code.trim() || code.length > 40) {
    return res.status(400).json({ error: 'Please enter a code.' })
  }

  const { data, error } = await supabase.rpc('redeem_access_code', { p_user: user.id, p_code: code, p_email: user.email ?? null })
  if (error || !data?.status) {
    return res.status(500).json({ error: 'Could not check the code. Please try again.' })
  }

  if (data.status === 'ok') return res.status(200).json({ until: data.access_until })
  if (data.status === 'not_started') {
    const from = new Date(data.starts_at).toLocaleDateString('en-GB', { day: 'numeric', month: 'long', timeZone: CODE_TIME_ZONE })
    return res.status(400).json({ error: `This code can be used from ${from}.` })
  }
  if (data.status === 'invalid') {
    const left = data.tries_left
    return res.status(400).json({ error: `This code isn't valid. ${left} ${left === 1 ? 'try' : 'tries'} left.` })
  }
  return res.status(data.status === 'blocked' ? 429 : 400).json({ error: MESSAGES[data.status] ?? 'This code cannot be used.' })
}
