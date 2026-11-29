// Every SES call the signup Functions make. The subscriber list is the SES contact list
// `blog`, topic `new-posts`, whose default is OPT_OUT: a contact with no preference for
// the topic is a pending signup, and the send step never mails it.
import {
  SESv2Client, GetContactCommand, CreateContactCommand, UpdateContactCommand, SendEmailCommand,
} from '@aws-sdk/client-sesv2';

export const LIST = 'blog';
export const TOPIC = 'new-posts';
export const FROM = 'Example Blog <news@example.com>';

// Region and the swa-signup access key come from the SWA app settings
// (AWS_REGION, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY), read by the SDK itself.
const client = new SESv2Client({});

export const getContact = (email) =>
  client.send(new GetContactCommand({ ContactListName: LIST, EmailAddress: email }))
    .catch((e) => (e.name === 'NotFoundException' ? null : Promise.reject(e)));

// UpdateContact clears AttributesData when it is left out (seen on the live list,
// 27 November 2026), so every write here sends the full attribute set. Leaving out
// TopicPreferences keeps them, which is what lets a pending write leave an existing
// subscription alone.
export const savePending = (email, attributes, exists) => {
  const input = { ContactListName: LIST, EmailAddress: email, AttributesData: JSON.stringify(attributes) };
  return client.send(exists ? new UpdateContactCommand(input) : new CreateContactCommand(input));
};

export const optIn = (email, attributes) =>
  client.send(new UpdateContactCommand({
    ContactListName: LIST,
    EmailAddress: email,
    UnsubscribeAll: false,
    TopicPreferences: [{ TopicName: TOPIC, SubscriptionStatus: 'OPT_IN' }],
    AttributesData: JSON.stringify(attributes),
  }));

// No ListManagementOptions: a one-off answer to a request carries no unsubscribe link.
export const sendConfirmation = (email, { subject, text }) =>
  client.send(new SendEmailCommand({
    FromEmailAddress: FROM,
    Destination: { ToAddresses: [email] },
    ConfigurationSetName: 'blog-posts',
    Content: { Simple: { Subject: { Data: subject, Charset: 'UTF-8' }, Body: { Text: { Data: text, Charset: 'UTF-8' } } } },
  }));
